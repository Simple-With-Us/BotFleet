import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct NativeMacQueuedSend: Identifiable, Sendable {
    public enum State: String, Sendable {
        case waiting, claimed, blocked, committed, interrupted, settled, cancelled
    }

    public let id: String
    public let submissionID: UUID
    public let botId: String
    public let threadId: String
    public let text: String
    public let attachmentCount: Int
    /// Unix epoch milliseconds, like the transcript.
    public let at: Double
    public let state: State
    public let failureMessage: String?
    public let revision: Int64

    static let messageIDPrefix = "queued-mac-"
    static let interruptedCopy = "This Mac couldn’t confirm how this turn ended.\u{00A0} Review the conversation before sending again."

    static func messageID(for submissionID: UUID) -> String {
        messageIDPrefix + submissionID.uuidString.lowercased()
    }

    func matchesWaiting(_ expected: Self) -> Bool {
        state == .waiting && expected.state == .waiting
            && revision == expected.revision && submissionID == expected.submissionID
            && id.utf8.elementsEqual(expected.id.utf8)
            && botId.utf8.elementsEqual(expected.botId.utf8)
            && threadId.utf8.elementsEqual(expected.threadId.utf8)
            && text.utf8.elementsEqual(expected.text.utf8)
            && attachmentCount == expected.attachmentCount && at == expected.at
            && failureMessage.map { Data($0.utf8) } == expected.failureMessage.map { Data($0.utf8) }
    }
}

/// A sidebar snapshot for one bot.  The caller passes nil when the native
/// queue is absent or unreadable, so an old successful read cannot linger.
public struct NativeMacQueueSidebarSummary: Equatable, Sendable {
    private struct Identity: Hashable {
        let bot: Data
        let thread: Data
    }

    private struct SubmissionIdentity: Hashable {
        let bot: Data
        let submission: UUID
    }

    public struct Owner: Sendable {
        public let botId: String
        public let threadIds: [String]

        public init(botId: String, threadIds: [String]) {
            self.botId = botId
            self.threadIds = threadIds
        }
    }

    public private(set) var waiting = 0
    public private(set) var active = 0
    public private(set) var attention = 0

    public static func byBot(
        owners: [Owner], rows: [NativeMacQueuedSend]?, activeTurns: [NativeMacQueuedSend]
    ) -> [Data: Self] {
        guard let rows else { return [:] }
        var ownedThreads = Set<Identity>()
        for owner in owners {
            let botKey = Data(owner.botId.utf8)
            for threadId in owner.threadIds {
                ownedThreads.insert(Identity(bot: botKey, thread: Data(threadId.utf8)))
            }
        }
        var summaries: [Data: Self] = [:]
        var activeSubmissions = Set<SubmissionIdentity>()
        for turn in activeTurns {
            let botKey = Data(turn.botId.utf8)
            guard ownedThreads.contains(Identity(bot: botKey, thread: Data(turn.threadId.utf8))),
                  activeSubmissions.insert(SubmissionIdentity(bot: botKey, submission: turn.submissionID)).inserted
            else { continue }
            summaries[botKey, default: Self()].active += 1
        }
        for row in rows {
            let botKey = Data(row.botId.utf8)
            guard ownedThreads.contains(Identity(bot: botKey, thread: Data(row.threadId.utf8))) else { continue }
            let isActive = activeSubmissions.contains(SubmissionIdentity(bot: botKey, submission: row.submissionID))
            switch row.state {
            case .waiting: if !isActive { summaries[botKey, default: Self()].waiting += 1 }
            case .claimed:
                if !isActive { summaries[botKey, default: Self()].active += 1 }
            case .blocked, .interrupted: summaries[botKey, default: Self()].attention += 1
            case .committed, .settled, .cancelled: break
            }
        }
        return summaries
    }
}

public enum NativeMacQueueError: LocalizedError, Equatable, Sendable {
    case unavailable, invalidPrompt, invalidAttachment, full, conflict, unfinished, inUse

    public var errorDescription: String? {
        switch self {
        case .unavailable: "This Mac’s message queue is unavailable."
        case .invalidPrompt: "Enter a message within the supported length."
        case .invalidAttachment: "A queued attachment is missing or unavailable."
        case .full: "This Mac’s message queue is full."
        case .conflict: "This submission was already used for a different message or was cancelled."
        case .unfinished: "Finish or dismiss this bot’s queued messages before deleting it."
        case .inUse: "Another running BotFleet window owns this Mac’s queue."
        }
    }
}

enum NativeMacQueueOutcome: String, Sendable {
    case completed = "turn.completed"
    case failed = "turn.failed"
    case aborted = "turn.aborted"
    case interrupted
}

struct NativeMacQueueRecord: Sendable {
    let entry: NativeMacQueuedSend
    let prompt: String
    let digest: String
    let outcome: NativeMacQueueOutcome?
}

/// Like the native host owner's sidecar, keep the same inode across launches.
final class NativeMacQueueLease: Sendable {
    private let descriptor: Int32

    init(databaseURL: URL) throws {
        let path = databaseURL.standardizedFileURL.resolvingSymlinksInPath().appendingPathExtension("queue.lock").path
        let fd = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw NativeMacQueueError.unavailable }
        do {
            try Self.validate(fd, path: path)
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                throw errno == EWOULDBLOCK ? NativeMacQueueError.inUse : NativeMacQueueError.unavailable
            }
            try Self.validate(fd, path: path)
            descriptor = fd
        } catch {
            _ = close(fd)
            throw error
        }
    }

    private static func validate(_ fd: Int32, path: String) throws {
        var opened = stat()
        var named = stat()
        guard fstat(fd, &opened) == 0, lstat(path, &named) == 0,
              opened.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), opened.st_mode & 0o077 == 0,
              opened.st_nlink == 1, opened.st_uid == getuid(),
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else {
            throw NativeMacQueueError.unavailable
        }
    }

    deinit { _ = close(descriptor) }
}

/// Linearizes runtime closure with the final SQLite acceptance transaction.
final class NativeMacQueueAuthorization: @unchecked Sendable {
    private let lock = NSLock()
    private let runtime: NativeMacQueueAuthorization?
    private var stopped = false

    init(runtime: NativeMacQueueAuthorization? = nil) { self.runtime = runtime }

    func invalidate() { lock.withLock { stopped = true } }

    func whileOpen<Value>(_ operation: () throws -> Value) throws -> Value {
        func locallyOpen() throws -> Value {
            try lock.withLock {
                guard !stopped else { throw CancellationError() }
                return try operation()
            }
        }
        if let runtime { return try runtime.whileOpen(locallyOpen) }
        return try locallyOpen()
    }
}

/// One queue per opened native runtime. All workers are scoped to this store.
public actor NativeMacSendQueue {
    public enum Event: Sendable {
        case changed
        case started(NativeMacQueuedSend)
        case frame(Frame)
    }

    static let countLimit = 64
    static let byteLimit = 256 * 1024
    private let database: DatabaseService
    private let waitForIdle: @Sendable (String) async -> Void
    private let dispatch: @Sendable (NativeMacQueueRecord, NativeMacQueueAuthorization) async throws -> AsyncStream<Frame>
    private let stopDispatch: @Sendable (String, String) async -> Void
    private let authorization = NativeMacQueueAuthorization()
    private var recovery: (id: UUID, task: Task<(NativeMacQueueLease?, [NativeMacQueueRecord]), Error>)?
    private var lease: NativeMacQueueLease?
    private var running = false
    private var stopped = false
    private var workers: [Data: Task<Void, Never>] = [:]
    private var pendingWakeups: Set<Data> = []
    private var observers: [UUID: AsyncStream<Event>.Continuation] = [:]
    private var activeEntries: [Data: NativeMacQueuedSend] = [:]
    private var stalledBots: Set<Data> = []

    init(
        database: DatabaseService,
        waitForIdle: @escaping @Sendable (String) async -> Void,
        stopDispatch: @escaping @Sendable (String, String) async -> Void = { _, _ in },
        dispatch: @escaping @Sendable (NativeMacQueueRecord, NativeMacQueueAuthorization) async throws -> AsyncStream<Frame>
    ) {
        self.database = database
        self.waitForIdle = waitForIdle
        self.stopDispatch = stopDispatch
        self.dispatch = dispatch
    }

    public func events() -> AsyncStream<Event> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Event>.makeStream(bufferingPolicy: .bufferingNewest(4096))
        guard !stopped else {
            continuation.finish()
            return stream
        }
        observers[id] = continuation
        for entry in activeEntries.values { continuation.yield(.started(entry)) }
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    public func start() async throws {
        guard !stopped else { throw NativeMacQueueError.unavailable }
        guard !running else { return }
        let current = recovery ?? (id: UUID(), task: Task {
            let lease = try await database.acquireNativeMacQueueLease()
            return (lease, try await database.recoverNativeMacQueue())
        })
        recovery = current
        let acquired: NativeMacQueueLease?
        let rows: [NativeMacQueueRecord]
        do {
            (acquired, rows) = try await current.task.value
        } catch {
            if recovery?.id == current.id { recovery = nil }
            throw error
        }
        guard !stopped else { throw NativeMacQueueError.unavailable }
        guard !running else { return }
        recovery = nil
        lease = acquired
        running = true
        publish(.changed)
        for row in rows where row.entry.state == .waiting { kick(botId: row.entry.botId) }
    }

    /// Stops admitting work before runtime teardown. Previously claimed rows
    /// require manual recovery unless their exact prompt already committed.
    public func stop() async {
        beginStopping()
        if let recovery { _ = try? await recovery.task.value }
        recovery = nil
        for task in Array(workers.values) { await task.value }
        lease = nil
    }

    public func beginStopping() {
        authorization.invalidate()
        stopped = true
        running = false
        recovery?.task.cancel()
        for task in workers.values { task.cancel() }
        for observer in observers.values { observer.finish() }
        observers.removeAll()
    }

    public func pending() async throws -> [NativeMacQueuedSend] {
        let rows = try await database.pendingNativeMacQueue()
        var firstStalled = stalledBots
        return rows.map(\.entry).compactMap { row in
            let stalled = firstStalled.remove(Data(row.botId.utf8)) != nil
            if row.state == .committed && !stalled { return nil }
            guard stalled, row.state != .blocked, row.state != .interrupted else { return row }
            let interrupted = row.state == .committed
            return NativeMacQueuedSend(
                id: row.id, submissionID: row.submissionID, botId: row.botId, threadId: row.threadId,
                text: row.text, attachmentCount: row.attachmentCount, at: row.at, state: interrupted ? .interrupted : .blocked,
                failureMessage: interrupted ? NativeMacQueuedSend.interruptedCopy
                    : "This Mac could not update the queue.\u{00A0} Retry or remove this message.",
                revision: row.revision
            )
        }
    }

    public func enqueue(
        botId: String, threadId: String, text: String, attachments: [PendingChatAttachment],
        submissionID: UUID
    ) async throws -> NativeMacQueuedSend {
        let text = try Self.checkedText(text, hasAttachments: !attachments.isEmpty)
        try await start()
        try Task.checkCancellation()
        let id = NativeMacQueuedSend.messageID(for: submissionID)
        let digest = Self.digest(text: text, attachments: attachments)
        if let prior = try await database.loadNativeMacQueue(id: id) {
            let row = try accepted(prior, botId: botId, threadId: threadId, text: text, digest: digest)
            if row.state == .waiting { kick(botId: botId) }
            return row
        }
        try await database.requireWritableDesktopThread(botId: botId, threadId: threadId)
        let store = await database.nativeMacQueueAttachmentStore()
        let batch: NativeMacChatAttachmentStore.Batch?
        if attachments.isEmpty {
            batch = nil
        } else {
            guard let store else { throw NativeMacQueueError.invalidAttachment }
            batch = try await store.save(attachments)
        }

        let prompt = ChatAttachments.composeMessage(text: text, attachments: batch?.attachments ?? [])
        let result: (row: NativeMacQueueRecord, inserted: Bool)
        do {
            guard !stopped else { throw NativeMacQueueError.unavailable }
            try Task.checkCancellation()
            guard prompt.utf8.count <= CompanionFieldLimits.messageContent else { throw NativeMacQueueError.invalidPrompt }
            result = try await database.enqueueNativeMacSend(
                submissionID: submissionID, botId: botId, threadId: threadId, text: text,
                prompt: prompt, attachmentCount: attachments.count, digest: digest, authorization: authorization
            )
        } catch {
            if let batch, let store {
                // Preserve files if a failed commit left its result uncertain.
                do {
                    let stored = try await database.loadNativeMacQueue(id: id)
                    let acceptedPrompt = if let state = stored?.entry.state,
                                            [.committed, .interrupted, .settled].contains(state) {
                        try await database.loadMessage(id: id)?.content
                    } else { stored?.prompt }
                    // An edit can replace the text before we resolve a
                    // lost receipt. The original files still belong to it.
                    let accepted = ChatAttachments.split(acceptedPrompt ?? "")
                    let usedPaths = Set((accepted.images + accepted.files).map { Data($0.utf8) })
                    if batch.attachments.allSatisfy({ !usedPaths.contains(Data($0.path.utf8)) }) {
                        await store.discard(batch)
                    }
                } catch {
                    // A subsequent retry will resolve the durable receipt.
                }
            }
            throw error
        }
        if !result.inserted, let batch, let store { await store.discard(batch) }
        let row = try accepted(result.row, botId: botId, threadId: threadId, text: text, digest: digest)
        if result.inserted { publish(.changed) }
        if row.state == .waiting { kick(botId: botId) }
        return row
    }

    /// Edit only the waiting revision displayed to the caller. The original
    /// acceptance receipt and ordered attachment paths stay with this row.
    @discardableResult
    public func edit(_ expected: NativeMacQueuedSend, text: String) async throws -> Bool {
        guard expected.state == .waiting else { return false }
        try await start()
        try Task.checkCancellation()
        guard let record = try await database.loadNativeMacQueue(id: expected.id),
              record.entry.matchesWaiting(expected) else { return false }
        let attachments = try Self.originalAttachments(record)
        let text = try Self.checkedText(text, hasAttachments: !attachments.isEmpty)
        let prompt = ChatAttachments.composeMessage(text: text, attachments: attachments)
        guard prompt.utf8.count <= CompanionFieldLimits.messageContent else { throw NativeMacQueueError.invalidPrompt }
        if !attachments.isEmpty {
            guard let store = await database.nativeMacQueueAttachmentStore() else { throw NativeMacQueueError.invalidAttachment }
            try await store.validateQueuedFiles(attachments.map(\.path))
        }
        try Task.checkCancellation()
        guard try await database.editNativeMacSend(record, text: text, prompt: prompt, authorization: authorization) else {
            return false
        }
        publish(.changed)
        kick(botId: expected.botId)
        return true
    }

    @discardableResult
    public func cancel(botId: String, threadId: String, id: String) async throws -> Bool {
        try await start()
        let key = Data(botId.utf8)
        let stalled = stalledBots.contains(key) && workers[key] == nil
        guard let cancelled = try await database.cancelNativeMacSend(
            botId: botId, threadId: threadId, id: id, allowStalled: stalled
        ) else {
            return false
        }
        if stalled { stalledBots.remove(key) }
        publish(.changed)
        kick(botId: botId)
        if let store = await database.nativeMacQueueAttachmentStore() {
            let attachments = ChatAttachments.split(cancelled.prompt)
            await store.discardQueuedFiles(attachments.images + attachments.files)
        }
        return true
    }

    @discardableResult
    public func retry(botId: String, threadId: String, id: String) async throws -> Bool {
        try await start()
        let key = Data(botId.utf8)
        let stalled = stalledBots.contains(key) && workers[key] == nil
        guard try await database.retryNativeMacSend(
            botId: botId, threadId: threadId, id: id, allowStalled: stalled
        ) else { return false }
        if stalled { stalledBots.remove(key) }
        publish(.changed)
        kick(botId: botId)
        return true
    }

    @discardableResult
    public func stopCurrent(botId: String, threadId: String, id: String) async -> Bool {
        guard let current = activeEntries[Data(botId.utf8)],
              current.threadId.utf8.elementsEqual(threadId.utf8),
              current.id.utf8.elementsEqual(id.utf8) else { return false }
        await stopDispatch(threadId, id)
        return true
    }

    @discardableResult
    public func acknowledge(botId: String, threadId: String, id: String) async throws -> Bool {
        try await start()
        let key = Data(botId.utf8)
        let stalled = stalledBots.contains(key) && workers[key] == nil
        guard try await database.acknowledgeNativeMacSend(
            botId: botId, threadId: threadId, id: id, allowStalled: stalled
        ) else { return false }
        if stalled { stalledBots.remove(key) }
        publish(.changed)
        kick(botId: botId)
        return true
    }

    private func accepted(
        _ record: NativeMacQueueRecord, botId: String, threadId: String, text: String, digest: String
    ) throws -> NativeMacQueuedSend {
        guard record.entry.botId.utf8.elementsEqual(botId.utf8),
              record.entry.threadId.utf8.elementsEqual(threadId.utf8), record.digest == digest,
              record.entry.state != .cancelled else { throw NativeMacQueueError.conflict }
        let row = record.entry
        // The digest always describes the initial submission. Echo that
        // text so a lost acceptance reply can be recovered after any edit.
        return NativeMacQueuedSend(
            id: row.id, submissionID: row.submissionID, botId: row.botId, threadId: row.threadId,
            text: text, attachmentCount: row.attachmentCount, at: row.at, state: row.state,
            failureMessage: [.committed, .interrupted, .settled].contains(row.state) ? nil : row.failureMessage,
            revision: row.revision
        )
    }

    private func kick(botId: String) {
        let key = Data(botId.utf8)
        guard running, !stalledBots.contains(key) else { return }
        if workers[key] != nil {
            pendingWakeups.insert(key)
            return
        }
        workers[key] = Task { await drain(botId: botId, key: key) }
    }

    private func drain(botId: String, key: Data) async {
        defer {
            workers.removeValue(forKey: key)
            if stalledBots.contains(key) { publish(.changed) }
            if pendingWakeups.remove(key) != nil { kick(botId: botId) }
        }
        var retryBusy = true
        while running, !Task.isCancelled {
            await waitForIdle(botId)
            guard running, !Task.isCancelled else { return }
            let record: NativeMacQueueRecord
            do {
                guard let next = try await retryStore({ try await database.claimNativeMacSend(botId: botId) }) else { return }
                record = next
            } catch {
                if running, !Task.isCancelled { stalledBots.insert(key) }
                return
            }
            publish(.changed)
            do {
                try Task.checkCancellation()
                try await validateAttachments(record)
                try Task.checkCancellation()
                let frames = try await dispatch(record, NativeMacQueueAuthorization(runtime: authorization))
                activeEntries[key] = record.entry
                publish(.started(record.entry))
                if let stored = try? await database.loadMessage(id: record.entry.id),
                   stored.threadId.utf8.elementsEqual(record.entry.threadId.utf8),
                   let message = NativeDesktopFleetSource.message(from: stored) {
                    publish(.frame(.message(threadId: stored.threadId, message: message)))
                }
                var terminal: NativeMacQueueOutcome?
                for await frame in frames {
                    if case .runtime(let event) = frame,
                       event.threadId.utf8.elementsEqual(record.entry.threadId.utf8),
                       let outcome = NativeMacQueueOutcome(rawValue: event.type) {
                        terminal = outcome
                    }
                    publish(.frame(frame))
                }
                if terminal == nil {
                    publish(.frame(.runtime(.init(
                        type: "turn.aborted", threadId: record.entry.threadId, delta: nil, streamKind: nil
                    ))))
                }
                activeEntries.removeValue(forKey: key)
                guard running, !Task.isCancelled else {
                    await stopDispatch(record.entry.threadId, record.entry.id)
                    return
                }
                do {
                    guard let terminal else { throw NativeMacQueueError.unavailable }
                    try await retryStore { try await database.settleNativeMacSend(id: record.entry.id, outcome: terminal) }
                } catch {
                    if running, !Task.isCancelled { stalledBots.insert(key) }
                    return
                }
                publish(.changed)
                retryBusy = true
            } catch {
                let busy = Self.isBusy(error)
                let safeToWait = busy && retryBusy && running && !Task.isCancelled
                do {
                    try await retryStore {
                        try await database.finishUncommittedNativeMacSend(
                            id: record.entry.id, failure: safeToWait ? nil : Self.failureMessage(error)
                        )
                    }
                    if try await database.loadNativeMacQueue(id: record.entry.id)?.entry.state == .committed {
                        stalledBots.insert(key)
                        return
                    }
                } catch {
                    if running, !Task.isCancelled { stalledBots.insert(key) }
                    return
                }
                publish(.changed)
                guard safeToWait else { return }
                retryBusy = false
            }
        }
    }

    private func retryStore<Value>(_ operation: () async throws -> Value) async throws -> Value {
        for attempt in 0..<2 {
            do { return try await operation() } catch {
                guard attempt == 0, !Task.isCancelled else { throw error }
                try await Task.sleep(for: .milliseconds(150))
            }
        }
        throw NativeMacQueueError.unavailable
    }

    private func validateAttachments(_ record: NativeMacQueueRecord) async throws {
        let split = ChatAttachments.split(record.prompt)
        let paths = split.images + split.files
        guard paths.count == record.entry.attachmentCount,
              split.display.utf8.elementsEqual(record.entry.text.utf8) else { throw NativeMacQueueError.invalidAttachment }
        guard !paths.isEmpty else { return }
        guard let store = await database.nativeMacQueueAttachmentStore() else { throw NativeMacQueueError.invalidAttachment }
        try await store.validateQueuedFiles(paths)
    }

    private static func checkedText(_ text: String, hasAttachments: Bool) throws -> String {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let split = ChatAttachments.split(text)
        guard !text.utf8.contains(0), text.utf8.count <= CompanionFieldLimits.messageContent,
              split.images.isEmpty, split.files.isEmpty, split.display.utf8.elementsEqual(text.utf8),
              !text.isEmpty || hasAttachments else { throw NativeMacQueueError.invalidPrompt }
        return text
    }

    private static func originalAttachments(_ record: NativeMacQueueRecord) throws -> [ChatPromptAttachment] {
        let text = record.entry.text
        guard let checked = try? checkedText(text, hasAttachments: record.entry.attachmentCount > 0),
              checked.utf8.elementsEqual(text.utf8) else {
            throw NativeMacQueueError.invalidAttachment
        }
        if record.entry.attachmentCount == 0 {
            guard record.prompt.utf8.elementsEqual(text.utf8) else { throw NativeMacQueueError.invalidAttachment }
            return []
        }
        let prefix = text.isEmpty ? "" : text + "\n\n"
        guard record.prompt.utf8.starts(with: prefix.utf8) else { throw NativeMacQueueError.invalidAttachment }
        let suffix = String(decoding: record.prompt.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        let markers = suffix.components(separatedBy: "\n\n")
        guard markers.count == record.entry.attachmentCount else { throw NativeMacQueueError.invalidAttachment }
        let attachments = try markers.map { marker in
            let split = ChatAttachments.split(marker)
            guard split.display.isEmpty, split.images.count + split.files.count == 1,
                  let path = split.images.first ?? split.files.first else { throw NativeMacQueueError.invalidAttachment }
            return ChatPromptAttachment(kind: split.images.isEmpty ? .file : .image, path: path)
        }
        guard Set(attachments.map { Data($0.path.utf8) }).count == attachments.count,
              ChatAttachments.composeMessage(text: text, attachments: attachments).utf8.elementsEqual(record.prompt.utf8)
        else { throw NativeMacQueueError.invalidAttachment }
        return attachments
    }

    private static func isBusy(_ error: Error) -> Bool {
        if case .turnAlreadyActive? = error as? EngineDriverError { return true }
        if case .turnAlreadyActive? = error as? NativeDesktopChatError { return true }
        return false
    }

    private static func failureMessage(_ error: Error) -> String {
        if let queueError = error as? NativeMacQueueError { return queueError.localizedDescription }
        if case .threadArchived? = error as? NativeDesktopChatError { return "This conversation is archived." }
        if case .threadNotOwned? = error as? NativeDesktopChatError { return "This conversation is unavailable." }
        if error is CancellationError { return "This Mac stopped before the queued message was accepted." }
        if isBusy(error) { return "This bot is still busy.\u{00A0} Retry when it is ready." }
        return "This Mac could not start the queued message.\u{00A0} Retry or remove it from the queue."
    }

    private static func digest(text: String, attachments: [PendingChatAttachment]) -> String {
        var digest = SHA256()
        func append(_ value: Data) {
            digest.update(data: Data("\(value.count):".utf8))
            digest.update(data: value)
        }
        append(Data(text.utf8))
        for attachment in attachments {
            append(Data(attachment.id.uuidString.utf8))
            append(Data(attachment.name.utf8))
            append(Data(attachment.mime.utf8))
            append(attachment.data)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func publish(_ event: Event) {
        for observer in observers.values { observer.yield(event) }
    }

    private func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
}
