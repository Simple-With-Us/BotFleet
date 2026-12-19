#if os(macOS)
import Foundation

/// Owns native room rounds and their SQLite transcript.  Provider turns are
/// temporary sessions; only the person's prompt and each speaker's reply
/// belong to the shared room thread.
actor NativeDesktopRoomService {
    private let database: DatabaseService
    private let engineCoordinator: EngineCoordinatorActor
    private let executionContext: MacExecutionContext
    private let engineSwitch: BotNativeEngineSwitchActor
    private struct Round {
        let generation: UUID
        let roomId: String
        let threadId: String
        let origin: NativeTurnOrigin
        var task: Task<Void, Never>?
    }
    private var rounds: [String: Round] = [:]
    // Actor methods can interleave while awaiting the store, a profile or the
    // workspace check.  Reserve before the first suspension on both paths.
    private var preparing: Set<String> = []
    private var stopped = false

    init(database: DatabaseService, engineCoordinator: EngineCoordinatorActor,
         executionContext: MacExecutionContext, engineSwitch: BotNativeEngineSwitchActor) {
        self.database = database
        self.engineCoordinator = engineCoordinator
        self.executionContext = executionContext
        self.engineSwitch = engineSwitch
    }

    func createRoom(_ request: MacNewRoomForm.Submission) async throws -> Room {
        guard !stopped else { throw NativeRuntimeServicesError.stopped }
        let roster = try await storedBots()
        var seen: Set<String> = []
        let members = request.memberIds.filter { seen.insert($0).inserted }
        guard let first = members.first, let lead = roster[first], members.allSatisfy({ roster[$0] != nil }) else {
            throw NativeDesktopRoomError.invalidMembers
        }
        let givenName = request.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = givenName.isEmpty ? "\(lead.name) & co." : givenName
        guard name.utf16.count <= 100 else { throw NativeDesktopRoomError.nameTooLong }
        let responder = request.defaultResponder ?? GroupResponder(kind: "member", botId: first)
        let policy: GroupResponder
        switch responder.kind {
        case "everyone", "mentions": policy = GroupResponder(kind: responder.kind)
        case "member" where members.contains(responder.botId ?? ""): policy = responder
        default: throw NativeDesktopRoomError.invalidResponder
        }
        let bulletin = request.bulletin.trimmingCharacters(in: .whitespacesAndNewlines)
        guard bulletin.utf16.count <= 12_000 else { throw NativeDesktopRoomError.bulletinTooLong }
        let folder = request.cwd.trimmingCharacters(in: .whitespacesAndNewlines)
        var cwd: String?
        if !folder.isEmpty {
            for id in members {
                cwd = try await executionContext.validateRoomFolder(folder, forBotId: id)
            }
        }
        let threadId = "thread-\(UUID().uuidString.lowercased())"
        let now = Date().timeIntervalSince1970 * 1_000
        let room = Room(id: "room-\(UUID().uuidString.lowercased())", threadId: threadId,
                        name: name, memberIds: members, defaultResponder: policy, bulletin: bulletin,
                        unread: false, createdAt: now, cwd: cwd, supportsScopedMessagePins: true)
        guard !stopped else { throw NativeRuntimeServicesError.stopped }
        try await database.insertNativeRoom(room)
        return room
    }

    /// Two actor snapshots supply the display list.  Save rechecks each selected bot.
    func availableMembers(_ bots: [Bot]) async -> [Bot] {
        guard !stopped, !Task.isCancelled else { return [] }
        let owners = await engineSwitch.nativeBotIDs()
        let registered = await executionContext.registeredThreadIDs()
        guard !stopped, !Task.isCancelled else { return [] }
        return bots.filter { bot in
            let key = Data(bot.id.utf8)
            return owners.contains(key) && registered[key] == Data(bot.threadId.utf8)
                && bot.hidden != true && !bot.isOff
                && !MacThreadArchive.isArchived(threadId: bot.threadId, of: bot)
        }
    }

    func isAvailableMember(_ bot: Bot) async -> Bool {
        guard !stopped, bot.hidden != true, !bot.isOff,
              !MacThreadArchive.isArchived(threadId: bot.threadId, of: bot),
              await engineSwitch.owner(for: bot.id) == .nativeSwift,
              let profile = await executionContext.registeredProfile(forBotId: bot.id) else { return false }
        return profile.id.utf8.elementsEqual(bot.id.utf8) && profile.threadId.utf8.elementsEqual(bot.threadId.utf8)
    }

    @discardableResult
    func changeMembers(
        _ room: Room, members: [Bot], responder: GroupResponder? = nil, bulletin: String? = nil
    ) async throws -> Room {
        guard !stopped else { throw NativeRuntimeServicesError.stopped }
        guard !room.isWorking, rounds[room.id] == nil, preparing.insert(room.id).inserted else {
            throw NativeRoomOrganizationError.busy
        }
        defer { preparing.remove(room.id) }
        guard let current = try await database.loadNativeRoom(id: room.id),
              current.hasSameNativeAudience(as: room) else { throw NativeRoomOrganizationError.membershipChanged }
        for bot in members {
            try Task.checkCancellation()
            guard await isAvailableMember(bot) else { throw NativeRoomOrganizationError.unavailableMember }
            if let folder = current.cwd, !folder.isEmpty {
                _ = try await executionContext.validateRoomFolder(folder, forBotId: bot.id)
            }
        }
        guard !stopped else { throw NativeRuntimeServicesError.stopped }
        return try await database.changeNativeRoomMembers(room, members: members, responder: responder, bulletin: bulletin)
    }

    func send(roomId: String, threadId: String, text: String) async throws -> NativeDesktopRoomTurn {
        try await send(roomId: roomId, threadId: threadId, text: text, origin: .unscoped)
    }

    func send(
        roomId: String, threadId: String, text: String, userMessageId: String, expectedRoom: Room? = nil
    ) async throws -> NativeDesktopRoomTurn {
        try await send(roomId: roomId, threadId: threadId, text: text,
                       origin: .companion(userMessageId: userMessageId), expectedRoom: expectedRoom)
    }

    func sendFromMacWindow(
        roomId: String, threadId: String, text: String, foreground: NativeForegroundChatActivity, expectedRoom: Room? = nil
    ) async throws -> NativeDesktopRoomTurn {
        try await send(roomId: roomId, threadId: threadId, text: text, origin: .macWindow,
                       foreground: foreground, expectedRoom: expectedRoom)
    }

    func sendFromMacWindow(
        roomReply request: NativeMacReplyRequest, expectedRoom room: Room, foreground: NativeForegroundChatActivity
    ) async throws -> NativeDesktopRoomTurn {
        guard let audience = request.reply.roomAudience, NativeMessageReply.audience(of: room) == audience else {
            throw NativeDesktopRoomError.wrongThread
        }
        let authorization = NativeMacQueueAuthorization()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await send(
                roomId: room.id, threadId: room.threadId, text: request.text, origin: .macWindow,
                foreground: foreground, expectedRoom: room, reply: (request, authorization)
            )
        } onCancel: {
            authorization.invalidate()
        }
    }

    private func send(
        roomId: String, threadId: String, text: String, origin requestedOrigin: NativeTurnOrigin,
        foreground: NativeForegroundChatActivity? = nil, expectedRoom: Room? = nil,
        reply: (request: NativeMacReplyRequest, authorization: NativeMacQueueAuthorization)? = nil
    ) async throws -> NativeDesktopRoomTurn {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw NativeDesktopChatError.emptyMessage }
        guard !stopped else { throw NativeRuntimeServicesError.stopped }
        guard rounds[roomId] == nil, preparing.insert(roomId).inserted else {
            throw NativeDesktopChatError.turnAlreadyActive(threadId: threadId)
        }
        defer { preparing.remove(roomId) }
        var resolvedRoom = try await database.loadNativeRoom(id: roomId)
        if let expectedRoom, resolvedRoom?.hasSameNativeAudience(as: expectedRoom) != true {
            throw NativeRoomOrganizationError.membershipChanged
        }
        let isTypedRoom = resolvedRoom != nil
        let origin: NativeTurnOrigin = requestedOrigin.isMacWindow && !isTypedRoom ? .unscoped : requestedOrigin
        if origin.userMessageId == nil && resolvedRoom == nil {
            resolvedRoom = try await database.loadRoom(id: roomId)
        }
        guard let room = resolvedRoom, room.id.utf8.elementsEqual(roomId.utf8),
              room.threadId.utf8.elementsEqual(threadId.utf8) else {
            throw NativeDesktopRoomError.wrongThread
        }
        if origin.isMacWindow {
            guard room.id.utf8.elementsEqual(roomId.utf8),
                  let thread = try await database.loadThread(id: threadId),
                  thread.id.utf8.elementsEqual(threadId.utf8), thread.botId == nil else {
                throw NativeDesktopRoomError.wrongThread
            }
        }
        let roster = try await storedBots()
        // Only the newly typed text can address speakers, even if the source mentions everyone.
        let speakers = NativeRoomRouting.responders(to: text, members: room.memberIds.compactMap { roster[$0] },
                                                    policy: room.defaultResponder)
        try Task.checkCancellation()
        guard !stopped else { throw NativeRuntimeServicesError.stopped }
        let generation = UUID()
        rounds[roomId] = Round(generation: generation, roomId: roomId, threadId: threadId, origin: origin)
        let human = MessageRecord(
            id: origin.userMessageId ?? "user-\(UUID().uuidString)", threadId: threadId, role: "user", content: text
        )
        let storedHuman: MessageRecord
        do {
            if let reply {
                // Cancellation and the insert share a gate.  A committed reply belongs to
                // the window even if the sheet closes just after the database returns.
                storedHuman = try await database.saveNativeRoomReply(reply.request, authorization: reply.authorization)
            } else {
                storedHuman = try await database.saveNativeRoomMessage(human, roomId: roomId, requireNewID: origin.userMessageId != nil)
                try Task.checkCancellation()
            }
            guard !stopped else { throw NativeRuntimeServicesError.stopped }
        } catch {
            rounds.removeValue(forKey: roomId)
            throw error
        }

        let (stream, output) = AsyncStream<Frame>.makeStream()
        emit(storedHuman, to: output)
        let foreground = origin.isMacWindow ? foreground : nil
        let destination = NativeCompanionChat.Destination.room(id: room.id, threadId: room.threadId)
        let linkedReply = reply?.request
        let task = Task {
            var ending: NativeForegroundChatActivity.Ending = .completed
            defer {
                if rounds[roomId]?.generation == generation {
                    rounds.removeValue(forKey: roomId)
                    foreground?.finish(destination, generation: generation, ending: Task.isCancelled ? .aborted : ending)
                }
                output.finish()
            }
            var state = room
            state.working = true
            output.yield(.room(state))
            var spoken: Set<String> = []
            var pending = speakers.reversed().map { (speaker: $0, canInvite: true) }
            while let (speaker, canInvite) = pending.popLast() {
                if Task.isCancelled { break }
                guard spoken.insert(speaker.id).inserted else { continue }
                do {
                    let reply = try await speak(
                        speaker.id, in: state, redactStoredReply: origin.userMessageId != nil,
                        linkedReply: linkedReply, output: output
                    )
                    if canInvite, let reply, reply.contains("@") {
                        try Task.checkCancellation()
                        let current = try await storedBots()
                        let peers = state.memberIds.filter { $0 != speaker.id }.compactMap { current[$0] }
                        let invited = NativeRoomRouting.responders(to: reply, members: peers, policy: .init(kind: "mentions"))
                        // A reply's mentions run before the next initial speaker.
                        // Invited speakers share this round's deduplication set and
                        // cannot extend the chain beyond the harness's one hop.
                        pending.append(contentsOf: invited.reversed().map { (speaker: $0, canInvite: false) })
                    }
                } catch {
                    if Task.isCancelled { break }
                    ending = .failed
                    // Provider errors may contain sensitive CLI output.  Only local
                    // admission errors are safe to present in a shared transcript.
                    let reason = (error as? NativeDesktopChatError)?.errorDescription
                        ?? (error as? NativeDesktopRoomError)?.errorDescription ?? "The native engine could not finish this reply."
                    let notice = MessageRecord(id: "notice-\(UUID().uuidString)", threadId: threadId, role: "system",
                                               content: "\(speaker.name): \(reason)")
                    do {
                        let storedNotice = try await database.saveNativeRoomMessage(notice, roomId: roomId)
                        emit(storedNotice, to: output)
                    } catch {
                        // Still surface a write failure to this window.
                        emit(notice, to: output)
                        end("turn.failed", threadId: threadId, output: output)
                        break
                    }
                    end("turn.failed", threadId: threadId, output: output)
                }
                // The round remains active while the next speaker is preparing.
                output.yield(.room(state))
            }
            state.working = false
            state.busyBotId = nil
            output.yield(.room(state))
            if Task.isCancelled, origin.userMessageId != nil { end("turn.aborted", threadId: threadId, output: output) }
        }
        rounds[roomId]?.task = task
        foreground?.begin(destination, generation: generation) { [weak self, roomId = room.id, threadId = room.threadId] in
            await self?.stopMacWindowRound(roomId: roomId, threadId: threadId, generation: generation) == true
        }
        output.onTermination = { reason in
            if case .cancelled = reason { task.cancel() }
        }
        return NativeDesktopRoomTurn(frames: stream, task: task)
    }

    private func stopMacWindowRound(roomId: String, threadId: String, generation: UUID) async -> Bool {
        guard let round = rounds[roomId], round.generation == generation, round.origin.isMacWindow,
              round.roomId.utf8.elementsEqual(roomId.utf8), round.threadId.utf8.elementsEqual(threadId.utf8),
              let task = round.task else { return false }
        task.cancel()
        await task.value
        return true
    }

    func stopCompanion(roomId: String, threadId: String, userMessageId: String) async {
        guard let round = rounds[roomId], round.roomId.utf8.elementsEqual(roomId.utf8),
              round.threadId.utf8.elementsEqual(threadId.utf8),
              round.origin.userMessageId?.utf8.elementsEqual(userMessageId.utf8) == true,
              let task = round.task else { return }
        task.cancel()
        await task.value
    }

    func shutdownAndDrain() async {
        stopped = true
        let tasks = rounds.values.compactMap(\.task)
        for task in tasks { task.cancel() }
        for task in tasks { await task.value }
    }

    private func speak(
        _ botId: String, in state: Room, redactStoredReply: Bool,
        linkedReply: NativeMacReplyRequest?, output: AsyncStream<Frame>.Continuation
    ) async throws -> String? {
        // A member the Node harness still owns is fenced before any turn
        // preparation, so the room round names that fence instead of
        // whatever a later preparation step happens to report.
        guard await engineSwitch.owner(for: botId) == .nativeSwift else {
            throw NativeDesktopChatError.runtimeNotNative(botId: botId)
        }
        let roster = try await storedBots()
        let members = state.memberIds.compactMap { roster[$0] }
        guard let speaker = members.first(where: { $0.id.utf8.elementsEqual(botId.utf8) }),
              speaker.hidden != true, !speaker.isOff else { return nil }
        let page = try await database.loadRecentMessages(forThread: state.threadId, limit: 30)
        if let linkedReply {
            guard let current = try await database.loadNativeRoom(id: state.id),
                  current.hasSameNativeAudience(as: state),
                  try await database.hasStoredNativeMacReply(linkedReply) else { throw NativeDesktopRoomError.wrongThread }
        }
        let prompt = NativeRoomRouting.prompt(
            room: state, speaker: speaker, members: members,
            history: page.messages.compactMap(NativeDesktopFleetSource.message), linkedReply: linkedReply
        )
        let providerId = "room-turn-\(UUID().uuidString.lowercased())"
        let authority = NativeRoomLaunchAuthority(
            roomId: state.id, roomThreadId: state.threadId, invocationId: providerId, responderBotId: speaker.id
        )
        try Task.checkCancellation()
        let input = try await executionContext.resolveRoomTurn(authority: authority, prompt: prompt, folder: state.cwd)
        try Task.checkCancellation()
        do {
            try await engineSwitch.beginTurn(botId: botId, callerRuntime: .nativeSwift, turnId: providerId)
        } catch BotEngineSwitchError.runtimeFenced {
            throw NativeDesktopChatError.runtimeNotNative(botId: botId)
        } catch BotEngineSwitchError.transitionInProgress {
            throw NativeDesktopChatError.runtimeSwitchInProgress(botId: botId)
        }
        var reply: String?
        do {
            // Preparation may suspend while the member is switched off or archived.
            if let current = try await storedBots()[botId], current.id.utf8.elementsEqual(botId.utf8),
               current.hidden != true, !current.isOff {
                try Task.checkCancellation()
                reply = try await withTaskCancellationHandler {
                    try await runSpeaker(current, input: input, in: state, authority: authority, redactStoredReply: redactStoredReply, output: output)
                } onCancel: {
                    authority.lifetime.promptGate.revoke()
                }
            }
        } catch {
            // The provider ID is private to this invocation.  Join its exact
            // teardown before releasing the native-vs-Node ownership fence.
            if Task.isCancelled {
                await engineCoordinator.cancelTurn(threadId: providerId)
                await authority.lifetime.cancelProcessesAndWait()
            }
            await engineSwitch.endTurn(botId: botId, turnId: providerId)
            throw error
        }
        await engineSwitch.endTurn(botId: botId, turnId: providerId)
        return reply
    }

    private func runSpeaker(
        _ speaker: Bot, input: TurnInput, in room: Room, authority: NativeRoomLaunchAuthority,
        redactStoredReply: Bool, output: AsyncStream<Frame>.Continuation
    ) async throws -> String {
        let events: AsyncStream<TurnEvent>
        do {
            events = try await NativeRoomLaunchAuthority.$current.withValue(authority) {
                try await engineCoordinator.sendRoomTurn(input: input)
            }
        } catch EngineDriverError.turnAlreadyActive {
            throw NativeDesktopRoomError.speakerBusy
        }
        var state = room
        state.busyBotId = speaker.id
        output.yield(.room(state))
        var answer = ""
        var completed = false
        for await event in events {
            switch event {
            case .completed: completed = true
            case .error: throw NativeDesktopRoomError.replyFailed
            case .textDelta(let delta) where !completed: answer += delta
            default: break
            }
            if !completed {
                for frame in NativeDesktopChatFrames.frames(for: event, threadId: state.threadId) { output.yield(frame) }
            }
        }
        try Task.checkCancellation()
        guard completed else { throw NativeDesktopRoomError.replyFailed }
        if !answer.isEmpty {
            let sender = Sender(botId: speaker.id, name: speaker.name, color: speaker.color)
            let completion = authority.lifetime.completion
            let route = completion?.route
            let storedText = redactStoredReply ? Redact.redactSecretsInText(answer) : answer
            let row = MessageRecord(id: "assistant-\(UUID().uuidString)", threadId: state.threadId,
                                    role: "assistant", content: storedText, model: route?.modelId,
                                    metadataJSON: try NativeReplyMetadata(
                                        route: route, from: sender, replyTiming: completion?.timing
                                    ).encodedJSON())
            let storedReply = try await database.saveNativeRoomMessage(row, roomId: state.id)
            emit(storedReply, to: output)
        }
        end("turn.completed", threadId: state.threadId, output: output)
        return answer
    }

    private func storedBots() async throws -> [String: Bot] {
        let records = try await database.loadBots()
        var bots: [String: Bot] = [:]
        for record in records {
            if let bot = try? JSONDecoder().decode(Bot.self, from: Data(record.rawJSON.utf8)), bot.id == record.id {
                bots[bot.id] = bot
            }
        }
        return bots
    }

    private func emit(_ row: MessageRecord, to output: AsyncStream<Frame>.Continuation) {
        if let message = NativeDesktopFleetSource.message(from: row) {
            output.yield(.message(threadId: row.threadId, message: message))
        }
    }

    private func end(_ type: String, threadId: String, output: AsyncStream<Frame>.Continuation) {
        output.yield(.runtime(RuntimeEvent(type: type, threadId: threadId)))
    }
}

enum NativeDesktopRoomError: LocalizedError, Equatable {
    case nameTooLong, invalidMembers, invalidResponder, bulletinTooLong, folderOutsideWorkspace
    case wrongThread, speakerBusy, replyFailed

    var errorDescription: String? {
        switch self {
        case .nameTooLong: return "Keep the room name within 100 characters."
        case .invalidMembers: return "Choose one or more bots from the current roster."
        case .invalidResponder: return "Choose a room member as the lead bot."
        case .bulletinTooLong: return "Keep the room bulletin within 12,000 characters."
        case .folderOutsideWorkspace: return "Choose a folder inside every member’s native workspace, or leave the folder blank."
        case .wrongThread: return "This conversation does not belong to the selected room."
        case .speakerBusy: return "This bot is already answering another conversation."
        case .replyFailed: return "The native engine could not finish this reply."
        }
    }
}
#endif
