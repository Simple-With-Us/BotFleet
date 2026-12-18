import Foundation
import SQLite3
import Testing
@testable import CompanionCore

@Suite("Native Mac Send Queue", .timeLimit(.minutes(1)))
struct NativeMacSendQueueTests {
    @Test("Sidebar summaries isolate exact bot and task ownership and queue states")
    func sidebarSummaries() {
        let owners = [
            NativeMacQueueSidebarSummary.Owner(botId: "bot-a", threadIds: ["main-a", "task-a"]),
            NativeMacQueueSidebarSummary.Owner(botId: "bot-b", threadIds: ["main-b"]),
            NativeMacQueueSidebarSummary.Owner(botId: "é", threadIds: ["accent"])
        ]
        func row(_ bot: String, _ thread: String, _ state: NativeMacQueuedSend.State) -> NativeMacQueuedSend {
            let submissionID = UUID()
            return NativeMacQueuedSend(
                id: NativeMacQueuedSend.messageID(for: submissionID), submissionID: submissionID,
                botId: bot, threadId: thread, text: "Send", attachmentCount: 0,
                at: 1, state: state, failureMessage: nil, revision: 0
            )
        }
        let startedFromWaiting = row("bot-a", "main-a", .waiting)
        let claimed = row("bot-a", "task-a", .claimed)
        let started = row("bot-a", "main-a", .committed)
        let rows = [
            startedFromWaiting, row("bot-a", "task-a", .waiting), claimed,
            row("bot-a", "task-a", .blocked), row("bot-a", "main-a", .interrupted),
            row("bot-b", "main-b", .waiting), row("bot-b", "main-b", .cancelled),
            row("bot-a", "main-b", .waiting), row("bot-b", "main-a", .blocked),
            row("e\u{301}", "accent", .waiting), row("é", "accent", .settled)
        ]
        let summaries = NativeMacQueueSidebarSummary.byBot(
            owners: owners, rows: rows,
            activeTurns: [startedFromWaiting, claimed, started, row("bot-b", "main-b", .claimed)]
        )
        #expect(summaries[Data("bot-a".utf8)]?.waiting == 1)
        #expect(summaries[Data("bot-a".utf8)]?.active == 3)
        #expect(summaries[Data("bot-a".utf8)]?.attention == 2)
        #expect(summaries[Data("bot-b".utf8)]?.waiting == 1)
        #expect(summaries[Data("bot-b".utf8)]?.active == 1)
        #expect(summaries[Data("bot-b".utf8)]?.attention == 0)
        #expect(summaries[Data("é".utf8)] == nil)
        #expect(NativeMacQueueSidebarSummary.byBot(owners: owners, rows: nil, activeTurns: [started]).isEmpty)
    }

    @Test("Editing preserves FIFO, ordered attachment files, and the original enqueue receipt")
    func editsWaitingTextInPlace() async throws {
        let fixture = try QueueDatabaseFixture()
        defer { fixture.cleanup() }
        let database = try await fixture.prepare()
        let queue = holdingQueue(database)
        defer { Task { await queue.stop() } }
        let nonce = UUID()
        let files = [
            PendingChatAttachment(name: "first.txt", mime: "text/plain", data: Data("First file".utf8)),
            PendingChatAttachment(name: "middle.png", mime: "image/png", data: Data([137, 80, 78, 71, 13, 10, 26, 10])),
            PendingChatAttachment(name: "last.txt", mime: "text/plain", data: Data("Last file".utf8))
        ]
        let original = try await queue.enqueue(
            botId: "bot-a", threadId: "thread-a", text: "Original", attachments: files, submissionID: nonce
        )
        let second = try await seed(database, thread: "thread-b", text: "Next")
        let originalRecord = try #require(try await database.loadNativeMacQueue(id: original.id))
        let displayed = try #require(try await queue.pending().first)
        #expect(try await queue.edit(displayed, text: "  Edited text  "))
        let rows = try await queue.pending()
        #expect(rows.map(\.id) == [original.id, second.entry.id])
        let edited = try #require(rows.first)
        #expect(edited.text == "Edited text")
        #expect(edited.revision == displayed.revision + 1)
        #expect(edited.submissionID == nonce && edited.at == displayed.at && edited.threadId == "thread-a")
        #expect(edited.attachmentCount == files.count)
        let stored = try #require(try await database.loadNativeMacQueue(id: original.id))
        #expect(stored.prompt == "Edited text" + String(originalRecord.prompt.dropFirst("Original".count)))
        #expect(stored.digest == originalRecord.digest)

        let replay = try await queue.enqueue(
            botId: "bot-a", threadId: "thread-a", text: "Original", attachments: files, submissionID: nonce
        )
        #expect(replay.id == original.id && replay.text == original.text)
        await #expect(throws: NativeMacQueueError.conflict) {
            _ = try await queue.enqueue(
                botId: "bot-a", threadId: "thread-a", text: "Edited text", attachments: files, submissionID: nonce
            )
        }
        #expect(try await queue.pending().first?.text == "Edited text")
        await queue.stop()

        let reopened = try DatabaseService(path: fixture.path)
        let claimed = try #require(try await reopened.claimNativeMacSend(botId: "bot-a"))
        #expect(claimed.entry.id == original.id && claimed.prompt == stored.prompt)
        let receipt = try await reopened.claimCompanionPrompt(
            prompt(claimed), botId: "bot-a", roomId: nil, nativeMacQueueAuthorization: NativeMacQueueAuthorization()
        )
        if case .stored = receipt {} else { Issue.record("Expected edited prompt to be committed") }
        #expect(try await reopened.loadMessage(id: original.id)?.content == stored.prompt)
        let paths = ChatAttachments.split(stored.prompt)
        try #require(paths.files.count == 2 && paths.images.count == 1)
        let ordered = [paths.files[0], paths.images[0], paths.files[1]]
        for (file, path) in zip(files, ordered) {
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == file.data)
        }
    }

    @Test("Waiting edits reject stale, claimed, cancelled, and revoked snapshots across a migration")
    func fencesWaitingEditsWithDurableRevisions() async throws {
        let fixture = try QueueDatabaseFixture()
        defer { fixture.cleanup() }
        let oldDatabase = try await fixture.prepare()
        let seeded = try await seed(oldDatabase, thread: "thread-a", text: "Original")
        try fixture.execute("ALTER TABLE native_mac_send_queue DROP COLUMN revision;")
        let database = try DatabaseService(path: fixture.path)
        let queue = holdingQueue(database)
        defer { Task { await queue.stop() } }
        try await queue.start()
        let original = try #require(try await queue.pending().first)
        #expect(original.id == seeded.entry.id && original.revision == 0)
        #expect(try await queue.edit(original, text: "Changed"))
        let changed = try #require(try await queue.pending().first)
        #expect(try await queue.edit(changed, text: original.text))
        let returned = try #require(try await queue.pending().first)
        #expect(returned.text == original.text && returned.revision == 2)
        #expect(try await queue.edit(original, text: "Stale edit") == false)

        let claimed = try #require(try await database.claimNativeMacSend(botId: "bot-a"))
        #expect(claimed.entry.revision == returned.revision + 1)
        #expect(try await queue.edit(returned, text: "During claim") == false)
        try await database.finishUncommittedNativeMacSend(id: original.id, failure: nil)
        #expect(try await queue.edit(returned, text: "Before claim") == false)

        let waiting = try #require(try await database.loadNativeMacQueue(id: original.id))
        let closed = NativeMacQueueAuthorization()
        closed.invalidate()
        await #expect(throws: CancellationError.self) {
            _ = try await database.editNativeMacSend(waiting, text: "Closed", prompt: "Closed", authorization: closed)
        }
        let (ready, release) = AsyncStream<Void>.makeStream()
        let cancelled = Task {
            for await _ in ready {}
            return try await database.editNativeMacSend(
                waiting, text: "Cancelled", prompt: "Cancelled", authorization: NativeMacQueueAuthorization()
            )
        }
        cancelled.cancel()
        release.finish()
        await #expect(throws: CancellationError.self) { _ = try await cancelled.value }
        #expect(try await database.loadNativeMacQueue(id: original.id)?.prompt == original.text)
        #expect(try await queue.cancel(botId: "bot-a", threadId: "thread-a", id: original.id))
        #expect(try await queue.edit(waiting.entry, text: "After cancel") == false)
        await queue.stop()
    }

    @Test("Waiting edits reject injected markers, broken stored prompts, and missing attachments")
    func refusesAmbiguousQueuedAttachments() async throws {
        let fixture = try QueueDatabaseFixture()
        defer { fixture.cleanup() }
        let database = try await fixture.prepare()
        let queue = holdingQueue(database)
        defer { Task { await queue.stop() } }
        let file = PendingChatAttachment(name: "fixture.txt", mime: "text/plain", data: Data("File".utf8))
        let row = try await queue.enqueue(
            botId: "bot-a", threadId: "thread-a", text: "Original", attachments: [file], submissionID: UUID()
        )
        await #expect(throws: NativeMacQueueError.invalidPrompt) {
            _ = try await queue.edit(row, text: #"Unsafe <attached-file path="/fixture/other" />"#)
        }
        try fixture.execute("UPDATE native_mac_send_queue SET prompt = prompt || ' junk';")
        await #expect(throws: NativeMacQueueError.invalidAttachment) {
            _ = try await queue.edit(row, text: "An edit")
        }
        #expect(try await database.loadNativeMacQueue(id: row.id)?.entry.revision == row.revision)
        // A fresh row exercises the file check without the corrupt marker.
        let fresh = try await queue.enqueue(
            botId: "bot-a", threadId: "thread-b", text: "", attachments: [file], submissionID: UUID()
        )
        let saved = try #require(try await database.loadNativeMacQueue(id: fresh.id))
        let path = try #require(ChatAttachments.split(saved.prompt).files.first)
        try FileManager.default.removeItem(atPath: path)
        await #expect(throws: NativeMacQueueError.invalidAttachment) {
            _ = try await queue.edit(fresh, text: "Missing file")
        }
        #expect(try await database.loadNativeMacQueue(id: fresh.id)?.prompt == saved.prompt)
        await queue.stop()
    }

    @Test("An interrupted head requires explicit recovery with the same receipt and preserves FIFO")
    func waitingAndInterruptedRowsSurviveReopen() async throws {
        let fixture = try QueueDatabaseFixture()
        defer { fixture.cleanup() }
        let database = try await fixture.prepare()
        let head = try await seed(database, thread: "thread-a", text: "first")
        let next = try await seed(database, thread: "thread-b", text: "second")
        let claimed = try await database.claimNativeMacSend(botId: "bot-a")
        #expect(claimed?.entry.id == head.entry.id)
        let refused = try await database.cancelNativeMacSend(botId: "bot-a", threadId: "thread-a", id: head.entry.id)
        #expect(refused == nil)

        let reopened = try DatabaseService(path: fixture.path)
        let recovered = try await reopened.recoverNativeMacQueue()
        #expect(recovered.map(\.entry.state) == [.blocked, .waiting])
        #expect(recovered.map(\.entry.id) == [head.entry.id, next.entry.id])
        let idle = try await reopened.claimNativeMacSend(botId: "bot-a")
        #expect(idle == nil)
        let wrongThread = try await reopened.retryNativeMacSend(botId: "bot-a", threadId: "thread-b", id: head.entry.id)
        #expect(!wrongThread)
        let retried = try await reopened.retryNativeMacSend(botId: "bot-a", threadId: "thread-a", id: head.entry.id)
        #expect(retried)
        let ready = try #require(try await reopened.claimNativeMacSend(botId: "bot-a"))
        #expect(ready.entry.submissionID == head.entry.submissionID)
        #expect(ready.entry.id == head.entry.id)

        let receipt = try await reopened.claimCompanionPrompt(
            prompt(ready), botId: "bot-a", roomId: nil, nativeMacQueueAuthorization: NativeMacQueueAuthorization()
        )
        if case .stored = receipt {} else { Issue.record("Expected a durable receipt") }
        let final = try DatabaseService(path: fixture.path)
        let pending = try await final.recoverNativeMacQueue()
        #expect(pending.map(\.entry.id) == [head.entry.id, next.entry.id])
        #expect(pending.map(\.entry.state) == [.interrupted, .waiting])
        #expect(pending.first?.entry.text == "first")
        let neverReplayed = try await final.retryNativeMacSend(botId: "bot-a", threadId: "thread-a", id: head.entry.id)
        #expect(!neverReplayed)
        let outOfScope = try await final.acknowledgeNativeMacSend(
            botId: "bot-a", threadId: "thread-b", id: head.entry.id, allowStalled: false
        )
        #expect(!outOfScope)
        let reviewed = try await final.acknowledgeNativeMacSend(
            botId: "bot-a", threadId: "thread-a", id: head.entry.id, allowStalled: false
        )
        #expect(reviewed)
        #expect(try await final.loadNativeMacQueue(id: head.entry.id)?.outcome == .interrupted)
        #expect(try await final.loadMessage(id: head.entry.id)?.content == "first")
    }

    @Test("Failed settlement stays visible and the exact head can be retried after SQLite recovers")
    func preservesRowsWhenSettlementCannotWrite() async throws {
        let fixture = try QueueDatabaseFixture()
        defer { fixture.cleanup() }
        let database = try await fixture.prepare()
        let head = try await seed(database, thread: "thread-a", text: "first")
        let next = try await seed(database, thread: "thread-b", text: "second")
        try fixture.execute("""
            CREATE TRIGGER reject_queue_settlement BEFORE UPDATE OF state ON native_mac_send_queue
            WHEN NEW.state = 'blocked'
            BEGIN SELECT RAISE(ABORT, 'fixture rejected settlement'); END;
            """)
        let attempts = QueueAttempts()
        let queue = NativeMacSendQueue(database: database, waitForIdle: { _ in }) { row, gate in
            let attempt = await attempts.record(row.entry.id)
            if attempt == 1 { throw NativeMacQueueError.unavailable }
            _ = try await database.claimCompanionPrompt(
                self.prompt(row), botId: row.entry.botId, roomId: nil, nativeMacQueueAuthorization: gate
            )
            return AsyncStream { continuation in
                continuation.yield(.runtime(.init(
                    type: "turn.completed", threadId: row.entry.threadId, delta: nil, streamKind: nil
                )))
                continuation.finish()
            }
        }
        let stream = await queue.events()
        try await queue.start()
        var iterator = stream.makeAsyncIterator()
        while await iterator.next() != nil {
            let pending = try await queue.pending()
            if pending.first?.state == .blocked { break }
            try Task.checkCancellation()
        }
        #expect(try await queue.pending().map(\.state) == [.blocked, .waiting])
        #expect(await attempts.ids == [head.entry.id])
        #expect(try await database.loadMessage(id: head.entry.id) == nil)
        try fixture.execute("DROP TRIGGER reject_queue_settlement;")
        let wrong = try await queue.retry(botId: "bot-a", threadId: "thread-b", id: next.entry.id)
        #expect(!wrong)
        let recovered = try await queue.retry(botId: "bot-a", threadId: "thread-a", id: head.entry.id)
        #expect(recovered)
        var starts: [String] = []
        while let event = await iterator.next() {
            if case .started(let row) = event { starts.append(row.id) }
            if starts.count == 2 { break }
            try Task.checkCancellation()
        }
        #expect(starts == [head.entry.id, next.entry.id])
        #expect(await attempts.ids == [head.entry.id, head.entry.id, next.entry.id])
        #expect(try await database.loadMessage(id: head.entry.id)?.content == "first")
        #expect(try await database.loadNativeMacQueue(id: head.entry.id)?.outcome == .completed)
        await queue.stop()
    }

    @Test("Acceptance, wrong-host attachment refusal, cancellation and repeated submission use exact receipts")
    func scopedAttachmentsAndNonce() async throws {
        let fixture = try QueueDatabaseFixture()
        defer { fixture.cleanup() }
        let database = try await fixture.prepare()
        let queue = NativeMacSendQueue(
            database: database,
            waitForIdle: { _ in try? await Task.sleep(for: .seconds(30)) },
            dispatch: { _, _ in
                Issue.record("The fixture bot should remain busy")
                throw NativeMacQueueError.unavailable
            }
        )
        let nonce = UUID()
        let file = PendingChatAttachment(name: "sample.txt", mime: "text/plain", data: Data("sample".utf8))
        let row = try await queue.enqueue(
            botId: "bot-a", threadId: "thread-a", text: "read this", attachments: [file], submissionID: nonce
        )
        let replay = try await queue.enqueue(
            botId: "bot-a", threadId: "thread-a", text: "read this", attachments: [file], submissionID: nonce
        )
        #expect(replay.id == row.id)
        let saved = try #require(try await database.loadNativeMacQueue(id: row.id))
        let path = try #require(ChatAttachments.split(saved.prompt).files.first)
        #expect((path as NSString).deletingLastPathComponent == fixture.directory.appendingPathComponent("attachments").path)
        #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == file.data)
        let foreignDirectory = fixture.directory.appendingPathComponent("unrelated", isDirectory: true)
        try FileManager.default.createDirectory(at: foreignDirectory, withIntermediateDirectories: false)
        let foreign = NativeMacChatAttachmentStore(directory: foreignDirectory)
        await #expect(throws: NativeMacQueueError.invalidAttachment) { try await foreign.validateQueuedFiles([path]) }

        await #expect(throws: NativeMacQueueError.conflict) {
            _ = try await queue.enqueue(
                botId: "bot-a", threadId: "thread-b", text: "read this", attachments: [file], submissionID: nonce
            )
        }
        let wrong = try await queue.cancel(botId: "bot-a", threadId: "thread-b", id: row.id)
        #expect(!wrong)
        #expect(FileManager.default.fileExists(atPath: path))
        let cancelled = try await queue.cancel(botId: "bot-a", threadId: "thread-a", id: row.id)
        #expect(cancelled)
        #expect(!FileManager.default.fileExists(atPath: path))
        await queue.stop()
    }

    @Test("A closed dispatch gate and an archived conversation leave the prompt unaccepted")
    func stopAndArchiveFence() async throws {
        let database = try DatabaseService()
        try await QueueDatabaseFixture.populate(database)
        let queued = try await seed(database, thread: "thread-b", text: "preserve this")
        let record = try #require(try await database.claimNativeMacSend(botId: "bot-a"))
        let gate = NativeMacQueueAuthorization()
        gate.invalidate()
        await #expect(throws: CancellationError.self) {
            _ = try await database.claimCompanionPrompt(
                prompt(record), botId: "bot-a", roomId: nil, nativeMacQueueAuthorization: gate
            )
        }
        let archived = StoredBotRecord(
            id: "bot-a", name: "Fixture", createdAt: 1,
            rawJSON: #"{"tasks":[{"threadId":"thread-b","archivedAt":1000}]}"#
        )
        try await database.upsertBot(archived)
        await #expect(throws: NativeDesktopChatError.threadArchived(threadId: "thread-b")) {
            _ = try await database.claimCompanionPrompt(
                prompt(record), botId: "bot-a", roomId: nil, nativeMacQueueAuthorization: NativeMacQueueAuthorization()
            )
        }
        #expect(try await database.loadMessage(id: queued.entry.id) == nil)
        #expect(try await database.loadNativeMacQueue(id: queued.entry.id)?.entry.state == .claimed)
    }

    @Test("An independent runtime cannot recover this store until its queue owner stops")
    func exclusiveLease() async throws {
        let fixture = try QueueDatabaseFixture()
        defer { fixture.cleanup() }
        let primaryDatabase = try await fixture.prepare()
        let secondaryDatabase = try DatabaseService(path: fixture.path)
        let first = idleQueue(primaryDatabase)
        let second = idleQueue(secondaryDatabase)
        try await first.start()
        let seeded = try await seed(primaryDatabase, thread: "thread-a", text: "preserve the live claim")
        _ = try await primaryDatabase.claimNativeMacSend(botId: "bot-a")
        await #expect(throws: NativeMacQueueError.inUse) { try await second.start() }
        #expect(try await secondaryDatabase.loadNativeMacQueue(id: seeded.entry.id)?.entry.state == .claimed)
        await first.stop()
        try await second.start()
        #expect(try await second.pending().first?.state == .blocked)
        await second.stop()
    }

    @Test("Archive and bot deletion cannot orphan waiting or interrupted receipts")
    func destructiveActionsPreserveQueueAfterReopen() async throws {
        let fixture = try QueueDatabaseFixture()
        defer { fixture.cleanup() }
        let database = try await fixture.prepare()
        let botID = "bot-a"
        let rawJSON = """
            {"id":"bot-a","threadId":"thread-a","name":"Fixture","title":"Assistant","description":"",
            "notifications":false,"color":"#3366ff","unread":false,
            "modelSelection":{"instanceId":"fixture","model":"fixture"},"createdAt":1}
            """
        try await database.upsertBot(StoredBotRecord(id: botID, name: "Fixture", createdAt: 1, rawJSON: rawJSON))
        let queued = try await seed(database, thread: "thread-b", text: "preserve this")
        await #expect(throws: NativeDesktopThreadArchiveError.working) {
            _ = try await database.setDesktopThreadArchived(
                botId: botID, threadId: "thread-b", expectedArchivedAt: nil, archived: true
            )
        }
        let claimed = try #require(try await database.claimNativeMacSend(botId: botID))
        _ = try await database.claimCompanionPrompt(
            prompt(claimed), botId: botID, roomId: nil, nativeMacQueueAuthorization: NativeMacQueueAuthorization()
        )
        let reopened = try DatabaseService(path: fixture.path)
        _ = try await reopened.recoverNativeMacQueue()
        await #expect(throws: NativeMacQueueError.unfinished) { try await reopened.deleteDesktopBot(id: botID) }
        await #expect(throws: NativeDesktopThreadArchiveError.working) {
            _ = try await reopened.setDesktopThreadArchived(
                botId: botID, threadId: "thread-b", expectedArchivedAt: nil, archived: true
            )
        }
        let reviewed = try await reopened.acknowledgeNativeMacSend(
            botId: botID, threadId: "thread-b", id: queued.entry.id, allowStalled: false
        )
        #expect(reviewed)
        let archived = try await reopened.setDesktopThreadArchived(
            botId: botID, threadId: "thread-b", expectedArchivedAt: nil, archived: true
        )
        #expect(archived.archivedAt != nil)
    }

    @Test("A delayed Stop from one queued turn cannot stop its successor on the same thread")
    func stopOnlyAffectsTheDisplayedQueuedTurn() async throws {
        let database = try DatabaseService()
        try await QueueDatabaseFixture.populate(database)
        let first = try await seed(database, thread: "thread-b", text: "first")
        let second = try await seed(database, thread: "thread-b", text: "second")
        let head = AsyncStream<Frame>.makeStream()
        let next = AsyncStream<Frame>.makeStream()
        let queue = NativeMacSendQueue(
            database: database,
            waitForIdle: { _ in },
            stopDispatch: { thread, id in
                #expect(thread == "thread-b")
                #expect(id == first.entry.id)
                head.continuation.yield(.runtime(.init(
                    type: "turn.aborted", threadId: thread, delta: nil, streamKind: nil
                )))
                head.continuation.finish()
            },
            dispatch: { row, gate in
                _ = try await database.claimCompanionPrompt(
                    prompt(row), botId: "bot-a", roomId: nil, nativeMacQueueAuthorization: gate
                )
                return row.entry.id == first.entry.id ? head.stream : next.stream
            }
        )
        let events = await queue.events()
        try await queue.start()
        var started: [String] = []
        for await event in events {
            if case .started(let row) = event {
                started.append(row.id)
                let wrongThread = await queue.stopCurrent(botId: "bot-a", threadId: "thread-a", id: row.id)
                #expect(!wrongThread)
                let stopped = await queue.stopCurrent(botId: "bot-a", threadId: "thread-b", id: first.entry.id)
                if row.id == first.entry.id {
                    #expect(stopped)
                } else {
                    #expect(!stopped)
                    next.continuation.yield(.runtime(.init(
                        type: "turn.completed", threadId: row.threadId, delta: nil, streamKind: nil
                    )))
                    next.continuation.finish()
                }
            }
            if case .changed = event, started.count == 2,
               try await database.loadNativeMacQueue(id: second.entry.id)?.outcome == .completed { break }
            try Task.checkCancellation()
        }
        await queue.stop()
        #expect(started == [first.entry.id, second.entry.id])
        #expect(try await database.loadNativeMacQueue(id: first.entry.id)?.outcome == .aborted)
        #expect(try await database.loadNativeMacQueue(id: second.entry.id)?.outcome == .completed)
    }

    @Test("A queued response redacts credentials across deltas before transcript storage")
    func redactsQueuedOutput() async throws {
        let database = try DatabaseService()
        try await QueueDatabaseFixture.populate(database)
        let queued = try await seed(database, thread: "thread-b", text: "send once")
        _ = try await database.claimNativeMacSend(botId: "bot-a")
        let driver = QueueTestDriver(engineId: "primary", events: [
            .textDelta("Stored npm_"),
            .textDelta(String(repeating: "g", count: 20) + " safely"),
            .completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil)
        ])
        let dispatcher = TurnDispatcherActor(database: database, maxRetriesPerEngine: 0)
        let events = try await dispatcher.dispatchTurn(
            input: TurnInput(threadId: "thread-b", botId: "bot-a", prompt: queued.prompt),
            fallbackChain: [driver],
            origin: .queuedMac(userMessageId: queued.entry.id, authorization: NativeMacQueueAuthorization())
        )
        for await _ in events {}
        let replies = try await database.loadMessages(forThread: "thread-b").filter { $0.role == "assistant" }
        #expect(replies.map(\.content) == ["Stored «redacted 24 chars» safely"])
    }

    @Test("An admitted queue turn never retries or fails over after a driver attempt")
    func avoidsAnAmbiguousSecondDriverAttempt() async throws {
        let database = try DatabaseService()
        try await QueueDatabaseFixture.populate(database)
        let queued = try await seed(database, thread: "thread-b", text: "send once")
        _ = try await database.claimNativeMacSend(botId: "bot-a")
        let primary = QueueTestDriver(engineId: "primary", events: [
            .error(code: "timeout", message: "An attempt may have reached the engine")
        ])
        let fallback = QueueTestDriver(engineId: "fallback", events: [
            .completed(stopReason: "end_turn", inputTokens: nil, outputTokens: nil)
        ])
        let dispatcher = TurnDispatcherActor(database: database, maxRetriesPerEngine: 2)
        let events = try await dispatcher.dispatchTurn(
            input: TurnInput(threadId: "thread-b", botId: "bot-a", prompt: queued.prompt),
            fallbackChain: [primary, fallback],
            origin: .queuedMac(userMessageId: queued.entry.id, authorization: NativeMacQueueAuthorization())
        )
        for await _ in events {}
        #expect(await primary.attempts == 1)
        #expect(await fallback.attempts == 0)
        #expect(try await database.loadMessage(id: queued.entry.id)?.content == "send once")
    }

    private func holdingQueue(_ database: DatabaseService) -> NativeMacSendQueue {
        NativeMacSendQueue(database: database, waitForIdle: { _ in try? await Task.sleep(for: .seconds(300)) }) { _, _ in
            Issue.record("The fixture bot should remain busy")
            throw NativeMacQueueError.unavailable
        }
    }

    private func idleQueue(_ database: DatabaseService) -> NativeMacSendQueue {
        NativeMacSendQueue(database: database, waitForIdle: { _ in }) { _, _ in
            Issue.record("The fixture must not replay claimed work")
            throw NativeMacQueueError.unavailable
        }
    }

    private func seed(_ database: DatabaseService, thread: String, text: String) async throws -> NativeMacQueueRecord {
        try await database.enqueueNativeMacSend(
            submissionID: UUID(), botId: "bot-a", threadId: thread, text: text,
            prompt: text, attachmentCount: 0, digest: "fixture"
        ).row
    }

    private func prompt(_ row: NativeMacQueueRecord) -> MessageRecord {
        MessageRecord(
            id: row.entry.id, threadId: row.entry.threadId, role: "user", kind: "text", content: row.prompt, createdAt: 1
        )
    }
}

private actor QueueTestDriver: EngineDriver {
    nonisolated let engineId: String
    private let events: [TurnEvent]
    private(set) var attempts = 0

    init(engineId: String, events: [TurnEvent]) {
        self.engineId = engineId
        self.events = events
    }

    func sendTurn(input: TurnInput) async throws -> AsyncStream<TurnEvent> {
        attempts += 1
        return AsyncStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }

    func cancelTurn(threadId: String) async {}
}

private actor QueueAttempts {
    private(set) var ids: [String] = []

    func record(_ id: String) -> Int {
        ids.append(id)
        return ids.count
    }
}

private struct QueueDatabaseFixture {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    var path: String { directory.appendingPathComponent("fixture.sqlite").path }

    func prepare() async throws -> DatabaseService {
        let database = try DatabaseService(path: path)
        try await Self.populate(database)
        return database
    }

    static func populate(_ database: DatabaseService) async throws {
        try await database.upsertBot(StoredBotRecord(id: "bot-a", name: "Fixture", createdAt: 1, rawJSON: "{}"))
        for id in ["thread-a", "thread-b"] {
            try await database.upsertThread(ThreadRecord(id: id, title: id, botId: "bot-a"))
        }
    }

    func execute(_ sql: String) throws {
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        try #require(sqlite3_open_v2(path, &connection, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        try #require(sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK)
    }

    func cleanup() { try? FileManager.default.removeItem(at: directory) }
}
