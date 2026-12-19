import CryptoKit
import Foundation

/// Binds the exact paired user message to its replay scope at insertion.
struct NativePairedPromptOwner: Sendable {
    @TaskLocal static var current: Self?
    private static let metadataKey = "nativePairedPromptOwner"

    let messageID: String
    let threadID: String
    let text: String
    let admissionKey: String
    let pairedFile: NativePairedFileCommit?

    func metadataForInsert(_ message: MessageRecord) throws -> String? {
        guard message.id.utf8.elementsEqual(messageID.utf8), message.threadId.utf8.elementsEqual(threadID.utf8),
              message.role == "user", message.kind == "text", message.content.utf8.elementsEqual(text.utf8) else {
            return nil
        }
        var metadata: [String: Any] = [:]
        if let json = message.metadataJSON {
            guard let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
                throw DatabaseError.executionFailed("Paired prompt metadata must be a JSON object")
            }
            metadata = object
        }
        metadata[Self.metadataKey] = admissionKey
        return String(decoding: try JSONSerialization.data(withJSONObject: metadata), as: UTF8.self)
    }

    static func recordedKey(in message: MessageRecord) -> String? {
        guard let json = message.metadataJSON,
              let metadata = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            return nil
        }
        return metadata[metadataKey] as? String
    }
}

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
        case invalidPrompt, invalidRequestID, missingConversation, unavailable, busy, conflict, fileNotAccepted
    }

    enum Event: Sendable {
        case busy(Destination, Bool)
        case foregroundTerminal(Destination, NativeForegroundChatActivity.Ending)
        case profile(NativeBotProfile)
        case roomSettings(Room)
        case frame(Frame)
        // Only this actor can project provider permissions and questions as paired cards.
        case interaction(Frame)
        case windowInteraction(Frame, NativeWindowApprovalAccess.Audience)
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
        let send: @Sendable (_ room: Room, _ text: String, _ messageId: String)
            async throws -> AsyncStream<Frame>
        let stop: @Sendable (_ roomId: String, _ threadId: String, _ messageId: String) async -> Void
    }

    private enum OwnedDestination {
        case bot(StoredBotRecord)
        case nativeRoom(Room)
    }

    private struct BotAvailability: Decodable {
        var off: Bool?
    }

    private struct Admission {
        let destination: Destination
        let text: String
        let fileBytes: Data?
        let task: Task<Receipt, Error>
    }

    private struct Turn {
        let generation: UUID
        let destination: Destination
        let messageId: String
        let admissionKey: String
        let deviceID: Data
        let deviceAuthorization: NativeApprovalAuthorization?
        let interactionAuthorization = NativeApprovalAuthorization()
        var interaction: NativeInteractiveApprovalBroker.Turn?
        var reader: Task<Void, Never>?
        var stopTask: Task<Void, Never>?
        var stopRequested = false
    }

    private struct InteractionCard {
        let threadID: Data
        let generation: UUID
        let windowAudience: NativeWindowApprovalAccess.Audience?
        var message: Message
        var superseded = false
    }

    private struct SettledInteraction {
        let card: InteractionCard
        let settledAt: ContinuousClock.Instant
    }

    private let database: DatabaseService
    private static let interactionMessagePrefix = "native-approval-"
    private let send: Send
    private let stop: Stop
    private let roomTurns: RoomTurns?
    private let foreground: NativeForegroundChatActivity?
    private let approvals = NativeInteractiveApprovalBroker()
    private struct WindowTurn {
        let interaction: NativeInteractiveApprovalBroker.Turn
        let authorization: NativeApprovalAuthorization
        let questions: NativeMacPresetQuestions
        let audience: NativeWindowApprovalAccess.Audience
    }
    private var windowAccess: NativeWindowApprovalAccess?
    private var windowTurns: [Data: WindowTurn] = [:]
    private var foregroundObserver: Task<Void, Never>?
    private var profileObserver: Task<Void, Never>?
    private var roomSettingsObserver: Task<Void, Never>?
    private var approvalSubscription: Task<AsyncStream<NativeInteractiveApprovalBroker.Event>, Never>?
    private var approvalObserver: Task<Void, Never>?
    private var projectedInteractions: [String: InteractionCard] = [:]
    private var settledInteractions: [SettledInteraction] = []
    private var observedBrokerRevision: UInt64 = 0
    private var observedPendingInteractions: [NativeInteractiveApprovalBroker.Request] = []
    private var approvalRevision: UInt64 = 0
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

    func submit(
        _ destination: Destination, text: String, requestID: String, deviceID: String,
        authorization: NativeApprovalAuthorization? = nil, textFile: NativePairedFileSubmission? = nil
    ) async throws -> Receipt {
        let prompt = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !prompt.utf8.contains(0) else { throw Failure.invalidPrompt }
        if prompt.contains("<attached-") {
            // Only a computer-generated marker can link an attachment to a
            // paired message. Ordinary prose may still mention the tag name.
            let parts = ChatAttachments.split(prompt)
            guard parts.files.isEmpty, parts.images.isEmpty else { throw Failure.invalidPrompt }
        }
        if textFile != nil {
            guard case .bot = destination, authorization != nil else { throw Failure.unavailable }
        }
        guard !deviceID.isEmpty, !deviceID.utf8.contains(0), Self.isValidRequestID(requestID) else {
            throw Failure.invalidRequestID
        }
        guard authorization?.isAuthorized != false else { throw Failure.unavailable }

        // Keep the caller's message ID so a phone can match an echoed prompt
        // even without its HTTP receipt. Persist the pairing-scoped digest
        // with that row so only the originating pairing can replay it.
        let key = Data("\(deviceID.utf8.count):\(deviceID)\(requestID)".utf8)
        let digest = SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
        let admissionKey = "phone-\(digest)"
        let messageId = requestID
        if let pending = admissions[admissionKey] {
            guard pending.destination == destination, pending.text.utf8.elementsEqual(prompt.utf8),
                  pending.fileBytes == textFile?.file.data else {
                throw Failure.conflict
            }
            return try await pending.task.value
        }

        // A cancelled waiter cannot cancel or duplicate the durable turn.
        let task = Task {
            try await admit(
                destination, text: prompt, messageId: messageId, admissionKey: admissionKey,
                deviceID: Data(deviceID.utf8), authorization: authorization, textFile: textFile
            )
        }
        admissions[admissionKey] = Admission(destination: destination, text: prompt, fileBytes: textFile?.file.data, task: task)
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
        let interaction = endInteraction(key, generation: generation)
        if turn.reader != nil { beginStop(key) }
        if let interaction { await approvals.closeTurn(interaction) }
        if let reader = turn.reader {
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

    func respondToApproval(
        threadId: String, requestId: String, allow: Bool, authorization: NativeApprovalAuthorization?,
        windowAuthorization: NativeApprovalAuthorization? = nil
    ) async -> Bool {
        if let window = windowTurns[Data(threadId.utf8)] {
            guard window.authorization.isAuthorized, window.audience.permits(windowAuthorization) else { return false }
            return await approvals.respondAndWaitForDelivery(
                threadID: threadId, requestID: requestId, generation: window.interaction.generation,
                decision: allow ? .allowOnce : .deny, authorization: windowAuthorization
            )
        }
        guard let generation = liveInteractionGeneration(threadID: threadId) else { return false }
        return await approvals.respondAndWaitForDelivery(
            threadID: threadId, requestID: requestId, generation: generation,
            decision: allow ? .allowOnce : .deny, authorization: authorization
        )
    }

    func respondToQuestion(
        threadId: String, requestId: String, answer: String, authorization: NativeApprovalAuthorization?,
        windowAuthorization: NativeApprovalAuthorization? = nil
    ) async -> Bool {
        if let window = windowTurns[Data(threadId.utf8)] {
            guard window.authorization.isAuthorized, window.audience.permits(windowAuthorization) else { return false }
            return await approvals.answerAndWaitForDelivery(
                threadID: threadId, requestID: requestId, generation: window.interaction.generation,
                choice: answer, authorization: windowAuthorization
            )
        }
        guard let generation = liveInteractionGeneration(threadID: threadId) else { return false }
        return await approvals.answerAndWaitForDelivery(
            threadID: threadId, requestID: requestId, generation: generation,
            choice: answer, authorization: authorization
        )
    }

    func closeInteractions(deviceID: String? = nil) async {
        let device = deviceID.map { Data($0.utf8) }
        let closing = turns.filter { device == nil || device == $0.value.deviceID }
        let interactions = closing.compactMap { key, turn in endInteraction(key, generation: turn.generation) }
        for interaction in interactions { await approvals.closeTurn(interaction) }
    }

    func approvalSnapshot(
        windowAuthorization: NativeApprovalAuthorization? = nil, includeAnyWindow: Bool = false
    ) async -> (messages: [Data: [Message]], revision: UInt64, windowThreadIDs: Set<Data>) {
        let pending = await pendingInteractions()
        var messages: [Data: [Message]] = [:]
        var windowThreadIDs: Set<Data> = []
        func appendIfVisible(_ card: InteractionCard) {
            if let audience = card.windowAudience {
                guard includeAnyWindow ? !audience.isEmpty : audience.permits(windowAuthorization) else { return }
                windowThreadIDs.insert(card.threadID)
            }
            messages[card.threadID, default: []].append(card.message)
        }
        pruneSettledInteractions()
        for settled in settledInteractions { appendIfVisible(settled.card) }
        for request in pending where canProject(request) {
            appendIfVisible(rememberInteraction(request))
        }
        return (messages, approvalRevision, windowThreadIDs)
    }

    func setWindowApprovalAccess(_ access: NativeWindowApprovalAccess) { windowAccess = access }

    func openWindowInteraction(
        _ destination: Destination, generation: UUID, authorization: NativeApprovalAuthorization,
        questions: NativeMacPresetQuestions
    ) async -> NativeInteractiveApprovalBroker.Turn? {
        guard case .bot(let botID, let threadID) = destination, let audience = windowAccess?.audience(), !audience.isEmpty else { return nil }
        let key = Data(threadID.utf8)
        func isCurrent() -> Bool {
            !Task.isCancelled && authorization.isAuthorized && !audience.isEmpty
                && foreground?.generation(for: destination) == generation && turns[key] == nil && windowTurns[key] == nil
        }
        guard isCurrent() else { return nil }
        await ensureApprovalObservation()
        guard isCurrent(), let interaction = await approvals.openTurn(
            threadID: threadID, botID: botID, generation: generation, authorization: authorization, isWindow: true
        ) else { return nil }
        guard isCurrent(), await questions.bindWindowApprovals(generation: generation, authorization: authorization), isCurrent() else {
            await approvals.closeTurn(interaction)
            return nil
        }
        windowTurns[key] = WindowTurn(interaction: interaction, authorization: authorization, questions: questions, audience: audience)
        pruneSettledInteractions(replacedThread: key, keeping: generation)
        return interaction
    }

    func closeWindowInteraction(_ interaction: NativeInteractiveApprovalBroker.Turn) async {
        let key = Data(interaction.threadID.utf8)
        guard let window = windowTurns[key], window.interaction.generation == interaction.generation else { return }
        window.authorization.invalidate()
        windowTurns.removeValue(forKey: key)
        approvalRevision &+= 1
        await approvals.closeTurn(interaction)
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
        if roomSettingsObserver == nil {
            let changes = await database.nativeRoomSettingsChanges()
            if roomSettingsObserver == nil {
                roomSettingsObserver = Task { [weak self] in
                    for await room in changes {
                        guard let self, !Task.isCancelled else { return }
                        await self.publish(.roomSettings(room))
                    }
                }
            }
        }
        return stream
    }

    deinit {
        foregroundObserver?.cancel()
        profileObserver?.cancel()
        roomSettingsObserver?.cancel()
        approvalSubscription?.cancel()
        approvalObserver?.cancel()
    }

    private func publishForeground(_ event: NativeForegroundChatActivity.Event) {
        switch event {
        case .began(let destination): publish(.busy(destination, true))
        case .ended(let destination, let ending):
            publish(.foregroundTerminal(destination, ending))
            publish(.busy(destination, false))
        }
    }

    private func admit(
        _ destination: Destination, text: String, messageId: String, admissionKey: String,
        deviceID: Data, authorization: NativeApprovalAuthorization?, textFile: NativePairedFileSubmission?
    ) async throws -> Receipt {
        let threadId = destination.threadId
        let owned = try await validate(destination)
        let receipt = Receipt(threadId: threadId, messageId: messageId)
        // The wire identity is independent of the random local filename.
        // A replay checks its original pairing, content and destination
        // before any filesystem change or provider action.
        let storedKey: String
        let pairedFile: NativePairedFileCommit?
        let prompt: String
        if let textFile {
            guard case .bot(let bot) = owned, let authorization,
                  let store = await database.nativeMacQueueAttachmentStore() else { throw Failure.unavailable }
            storedKey = admissionKey + "-file-" + SHA256.hash(data: textFile.file.data).map { String(format: "%02x", $0) }.joined()
            let plan = store.planPairedFile(textFile, botID: bot.id, authorization: authorization)
            pairedFile = plan
            prompt = plan.compose(text)
            guard prompt.utf8.count <= CompanionFieldLimits.messageContent,
                  plan.matches(prompt: prompt, messageID: messageId, threadID: threadId) else {
                throw Failure.invalidPrompt
            }
        } else {
            pairedFile = nil
            storedKey = admissionKey
            prompt = text
        }
        if let prior = try await acceptedReceipt(
            receipt, text: text, admissionKey: storedKey, pairedFile: pairedFile
        ) { return prior }

        let dispatch: @Sendable () async throws -> AsyncStream<Frame>
        switch owned {
        case .bot(let bot):
            guard let availability = try? JSONDecoder().decode(BotAvailability.self, from: Data(bot.rawJSON.utf8)),
                  availability.off != true else { throw Failure.unavailable }
            dispatch = { try await self.send(bot.id, threadId, prompt, messageId) }
        case .nativeRoom(let room):
            // Keep the validated recipients across transcript and interaction setup.
            guard let roomTurns else { throw Failure.unavailable }
            dispatch = { try await roomTurns.send(room, text, messageId) }
        }

        let key = Data(threadId.utf8)
        // The foreground owner persists through broker teardown. A paired
        // send must not reserve a broker turn while that scope is retiring.
        guard turns[key] == nil, windowTurns[key] == nil,
              foreground?.generation(for: destination) == nil else { throw Failure.busy }
        let generation = UUID()
        turns[key] = Turn(
            generation: generation, destination: destination, messageId: messageId,
            admissionKey: admissionKey, deviceID: deviceID, deviceAuthorization: authorization
        )

        let knownMessageIDs: Set<String>
        let frames: AsyncStream<Frame>
        do {
            let page = try await database.loadRecentMessages(forThread: threadId, limit: NativeDesktopFleetSource.pageSize)
            knownMessageIDs = Set(page.messages.map(\.id))
            let interaction = await openInteraction(key, generation: generation)
            guard authorization?.isAuthorized != false else { throw Failure.unavailable }
            let owner = NativePairedPromptOwner(
                messageID: messageId, threadID: threadId, text: prompt, admissionKey: storedKey, pairedFile: pairedFile
            )
            frames = try await NativePairedPromptOwner.$current.withValue(owner) {
                if let interaction { return try await interaction.withProviderContext(dispatch) }
                return try await dispatch()
            }
        } catch {
            if let interaction = endInteraction(key, generation: generation) { await approvals.closeTurn(interaction) }
            if turns[key]?.generation == generation {
                turns.removeValue(forKey: key)
                publish(.busy(destination, false))
            }
            if let pairedFile {
                // A failed dispatcher can lose its receipt after commit.
                // Fence any late claim before checking SQLite. Never invite
                // a retry unless the request is provably absent.
                pairedFile.admission.invalidate()
                if let prior = try await acceptedReceipt(
                    receipt, text: text, admissionKey: storedKey, pairedFile: pairedFile
                ) { return prior }
                guard pairedFile.authorization.isAuthorized, pairedFile.listener.isAuthorized else {
                    throw Failure.unavailable
                }
                throw Failure.fileNotAccepted
            }
            if let error = error as? NativeDesktopChatError, case .turnAlreadyActive = error { throw Failure.busy }
            if case .protocolError(code: "duplicate_user_message_id", message: _)? = error as? EngineDriverError {
                if let prior = try await acceptedReceipt(
                    receipt, text: text, admissionKey: storedKey, pairedFile: pairedFile
                ) { return prior }
                throw Failure.conflict
            }
            throw Failure.unavailable
        }

        guard let turn = turns[key], turn.generation == generation else { throw Failure.unavailable }
        for (id, card) in projectedInteractions where card.threadID == key && card.generation != generation {
            projectedInteractions[id]?.superseded = true
        }
        pruneSettledInteractions(replacedThread: key, keeping: generation)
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
                guard room.id.utf8.elementsEqual(roomId.utf8),
                      room.threadId.utf8.elementsEqual(threadId.utf8) else { throw Failure.missingConversation }
                return .nativeRoom(room)
            }
            if let legacy = try await database.loadLegacyRoom(id: roomId),
               legacy.threadId.utf8.elementsEqual(threadId.utf8) {
                throw Failure.unavailable
            }
            throw Failure.missingConversation
        }
    }

    private func acceptedReceipt(
        _ receipt: Receipt, text: String, admissionKey: String, pairedFile: NativePairedFileCommit?
    ) async throws -> Receipt? {
        guard let prior = try await database.loadMessage(id: receipt.messageId) else { return nil }
        guard NativePairedPromptOwner.recordedKey(in: prior) == admissionKey,
              prior.threadId.utf8.elementsEqual(receipt.threadId.utf8), prior.role == "user", prior.kind == "text",
              pairedFile?.matchesReplay(prior: prior, text: text) ?? prior.content.utf8.elementsEqual(text.utf8)
        else { throw Failure.conflict }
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
                    if let interaction = endInteraction(key, generation: turn.generation) {
                        await approvals.closeTurn(interaction)
                    }
                    continue
                }
            default:
                continue
            }
            publish(.frame(frame))
        }

        if let interaction = endInteraction(key, generation: turn.generation) { await approvals.closeTurn(interaction) }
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

    private func liveInteractionGeneration(threadID: String) -> UUID? {
        guard let turn = turns[Data(threadID.utf8)], turn.interaction != nil,
              turn.interactionAuthorization.isAuthorized, turn.deviceAuthorization?.isAuthorized != false else {
            return nil
        }
        return turn.generation
    }

    private func openInteraction(_ key: Data, generation: UUID) async -> NativeInteractiveApprovalBroker.Turn? {
        guard !observers.isEmpty, let turn = turns[key], turn.generation == generation,
              case .bot(let botID, let threadID) = turn.destination,
              turn.interactionAuthorization.isAuthorized else { return nil }
        await ensureApprovalObservation()
        guard let interaction = await approvals.openTurn(
            threadID: threadID, botID: botID, generation: generation,
            authorization: turn.interactionAuthorization, deviceAuthorization: turn.deviceAuthorization
        ) else { return nil }
        guard turns[key]?.generation == generation, turn.interactionAuthorization.isAuthorized,
              turn.deviceAuthorization?.isAuthorized != false else {
            await approvals.closeTurn(interaction)
            return nil
        }
        turns[key]?.interaction = interaction
        return interaction
    }

    private func endInteraction(_ key: Data, generation: UUID) -> NativeInteractiveApprovalBroker.Turn? {
        guard let turn = turns[key], turn.generation == generation, turn.interactionAuthorization.isAuthorized else {
            return nil
        }
        // Stop and listener closure fence any queued broker response before actor suspension.
        turn.interactionAuthorization.invalidate()
        turns[key]?.interaction = nil
        approvalRevision &+= 1
        return turn.interaction
    }

    private func ensureApprovalObservation() async {
        guard approvalObserver == nil else { return }
        let subscription = approvalSubscription ?? Task { [approvals] in await approvals.observation().events }
        approvalSubscription = subscription
        let events = await subscription.value
        guard approvalObserver == nil else { return }
        approvalObserver = Task { [weak self] in
            for await event in events {
                guard !Task.isCancelled else { return }
                await self?.applyApprovalEvent(event)
            }
        }
        approvalSubscription = nil
    }

    private func pendingInteractions() async -> [NativeInteractiveApprovalBroker.Request] {
        let snapshot = await approvals.pendingSnapshot()
        if snapshot.revision > observedBrokerRevision {
            observedBrokerRevision = snapshot.revision
            observedPendingInteractions = snapshot.requests
            approvalRevision &+= 1
        }
        return observedPendingInteractions
    }

    private func canProject(_ request: NativeInteractiveApprovalBroker.Request) -> Bool {
        let key = Data(request.threadID.utf8)
        if let window = windowTurns[key] {
            return window.authorization.isAuthorized && window.interaction.generation == request.generation
                && window.interaction.botID.utf8.elementsEqual(request.botID.utf8)
        }
        guard let turn = turns[key], turn.destination == .bot(id: request.botID, threadId: request.threadID),
              turn.generation == request.generation else { return false }
        return liveInteractionGeneration(threadID: request.threadID) == request.generation
    }

    private func applyApprovalEvent(_ event: NativeInteractiveApprovalBroker.Event) async {
        switch event {
        case .opened(let request):
            let pending = await pendingInteractions()
            guard pending.contains(where: { $0.id == request.id }), canProject(request) else { return }
            let card = rememberInteraction(request)
            let frame = Frame.message(threadId: request.threadID, message: card.message)
            if let audience = card.windowAudience {
                guard let window = windowTurns[card.threadID] else { return }
                await window.questions.present(request, turn: window.interaction)
                guard (await pendingInteractions()).contains(where: { $0.id == request.id }), canProject(request) else { return }
                publish(.windowInteraction(frame, audience))
            } else {
                publish(.interaction(frame))
            }
        case .settled(let request, let decision):
            let answer: String? = switch decision {
            case .allowOnce: "Allow Once"
            case .deny: "Deny"
            case nil: nil
            }
            await settleInteraction(request, answer: answer)
        case .questionSettled(let request, let answer):
            await settleInteraction(request, answer: answer)
        }
    }

    private func settleInteraction(_ request: NativeInteractiveApprovalBroker.Request, answer: String?) async {
        guard var card = projectedInteractions.removeValue(forKey: request.id) else { return }
        if let answer { card.message.card?.answered = answer }
        else { card.message.card?.dismissed = true }
        let currentGeneration = turns[card.threadID]?.generation ?? windowTurns[card.threadID]?.interaction.generation ?? card.generation
        if !card.superseded, currentGeneration == card.generation {
            settledInteractions.append(SettledInteraction(card: card, settledAt: .now))
            let sameThread = settledInteractions.indices.filter { settledInteractions[$0].card.threadID == card.threadID }
            if sameThread.count > 4, let oldest = sameThread.first { settledInteractions.remove(at: oldest) }
            if settledInteractions.count > 32 { settledInteractions.removeFirst() }
            approvalRevision &+= 1
        }
        let frame = Frame.messagePatch(threadId: request.threadID, message: card.message)
        if let audience = card.windowAudience {
            publish(.windowInteraction(frame, audience))
            if let window = windowTurns[card.threadID] { await window.questions.dismiss(request) }
        } else {
            publish(.interaction(frame))
        }
    }

    private func pruneSettledInteractions(replacedThread: Data? = nil, keeping generation: UUID? = nil) {
        let now = ContinuousClock.now
        let count = settledInteractions.count
        settledInteractions.removeAll {
            $0.settledAt.duration(to: now) >= .seconds(300)
                || ($0.card.threadID == replacedThread && $0.card.generation != generation)
        }
        if settledInteractions.count != count { approvalRevision &+= 1 }
    }

    private func rememberInteraction(_ request: NativeInteractiveApprovalBroker.Request) -> InteractionCard {
        if let card = projectedInteractions[request.id] { return card }
        let options: OptionCard
        switch request.kind {
        case .approval(let tool, let description):
            options = OptionCard(
                title: "Approval Required", subtitle: description.isEmpty ? tool : description,
                options: ["Allow Once", "Deny"], requestId: request.id, tool: tool
            )
        case .question(let question):
            options = OptionCard(
                title: question.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "Question From Bot" : question.title,
                subtitle: question.prompt, options: question.choices.map(\.label), requestId: request.id
            )
        }
        let message = Message(
            id: Self.interactionMessagePrefix + request.id, role: .bot, kind: .options, at: request.openedAt, card: options
        )
        let threadKey = Data(request.threadID.utf8)
        let card = InteractionCard(
            threadID: threadKey, generation: request.generation, windowAudience: windowTurns[threadKey]?.audience, message: message
        )
        projectedInteractions[request.id] = card
        if projectedInteractions.count > 128 {
            // A dropped broker event can leave a stale card behind. Pending requests stay below 64.
            let pending = Set(observedPendingInteractions.map(\.id))
            if let oldest = projectedInteractions.filter({ !pending.contains($0.key) })
                .min(by: { $0.value.message.at < $1.value.message.at }) {
                projectedInteractions.removeValue(forKey: oldest.key)
            }
        }
        return card
    }

    private func publish(_ event: Event) {
        for observer in observers.values { observer.yield(event) }
    }

    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }

    private static func isValidRequestID(_ id: String) -> Bool {
        !id.hasPrefix(interactionMessagePrefix) && (1...200).contains(id.utf8.count) && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                || $0 == 45 || $0 == 46 || $0 == 58 || $0 == 95
        }
    }
}
