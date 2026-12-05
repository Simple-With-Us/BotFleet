// The fold. Everything here is a claim about what the user sees after a
// frame lands, so it is written against frames rather than internals.
import XCTest
@testable import CompanionCore

final class StoreTests: XCTestCase {
    func fleet() throws -> Fleet {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "bots-paged", withExtension: "json", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "bots-paged", withExtension: "json")
        )
        return try JSONDecoder().decode(Fleet.self, from: try Data(contentsOf: url))
    }

    func message(_ id: String, at: Double = 1, text: String = "hello") -> Message {
        var message = Message(id: id, role: .user, kind: .text, at: at)
        message.text = text
        return message
    }

    func hydrated() throws -> CompanionState {
        var state = CompanionState()
        state.hydrate(try fleet())
        return state
    }

    // MARK: - Hydration

    func testHydrateIndexesEveryThread() throws {
        let state = try hydrated()
        XCTAssertFalse(state.bots.isEmpty)
        for bot in state.bots {
            XCTAssertNotNil(state.messages[bot.threadId])
        }
        for room in state.rooms {
            XCTAssertEqual(state.transcript(forThread: room.threadId).count, room.messages?.count)
            XCTAssertEqual(state.hasMore[room.threadId], room.hasMore)
        }
    }

    // MARK: - Hydration merges scrollback instead of wiping it (IO12)

    func testRehydratingMergesTheFreshPageInsteadOfDiscardingPagedInScrollback() throws {
        var state = try hydrated()
        let threadId = try XCTUnwrap(state.bots.first?.threadId)
        let beforeCount = state.transcript(forThread: threadId).count

        // Simulate "Load earlier": an older page the fresh 50-message
        // hydrate below will not repeat.
        state.prepend(
            ThreadPage(messages: [message("older-page-1", at: 0)], hasMore: true),
            toThread: threadId
        )
        XCTAssertEqual(state.transcript(forThread: threadId).count, beforeCount + 1)

        state.hydrate(try fleet())

        XCTAssertTrue(
            state.transcript(forThread: threadId).contains { $0.id == "older-page-1" },
            "a foreground re-hydrate must not discard scrollback paged in earlier"
        )
        XCTAssertEqual(state.transcript(forThread: threadId).count, beforeCount + 1)
    }

    func testRehydratingReplacesOverlappingMessageIdsWithTheFreshCopy() throws {
        var state = try hydrated()
        let threadId = try XCTUnwrap(state.bots.first?.threadId)
        let existingId = try XCTUnwrap(state.transcript(forThread: threadId).first?.id)

        var edited = try fleet()
        if let index = edited.bots.firstIndex(where: { $0.threadId == threadId }) {
            edited.bots[index].messages = edited.bots[index].messages?.map { original in
                guard original.id == existingId else { return original }
                var patched = original
                patched.text = "edited server-side"
                return patched
            }
        }

        state.hydrate(edited)

        let merged = state.transcript(forThread: threadId).first { $0.id == existingId }
        XCTAssertEqual(merged?.text, "edited server-side")
    }

    func testRehydratingDoesNotUnlearnHasMoreOnceScrollbackAlreadyExtendsPastTheFreshPage() throws {
        var state = try hydrated()
        let threadId = try XCTUnwrap(state.bots.first?.threadId)
        // The fixture's bot already reports `hasMore: false` — establish
        // "there is more above" the way paging earlier actually would.
        state.prepend(
            ThreadPage(messages: [message("older-page-1", at: 0)], hasMore: true),
            toThread: threadId
        )
        XCTAssertEqual(state.hasMore[threadId], true)

        // A plain foreground re-hydrate re-fetches only the newest 50 and
        // reports `hasMore: false` for that narrow window — it must not
        // un-learn the boundary already resolved by paging further back.
        state.hydrate(try fleet())

        XCTAssertEqual(
            state.hasMore[threadId], true,
            "a 50-message re-hydrate must not overwrite a boundary already resolved by paging earlier"
        )
    }

    func testStubHydrateDoesNotWipeAnAlreadyLoadedThread() throws {
        // #609 changed hydrateSnapshot() to fetch only a one-message stub
        // per thread (`fleet(messages: 1)`), so launch no longer lays out
        // every bot's full scrollback; ChatView separately loads the full
        // page for a thread via `loadInitialMessages` the first time the
        // person opens it. Review on #609 (before IO12's merge fix landed
        // in #614) flagged that any LATER hydrate — push refresh,
        // reconnect, approval-reply — still only fetches that same
        // one-message stub, and would collapse an already-opened chat back
        // down to it. This proves the two now interact correctly: a stub
        // hydrate merges by id like any other hydrate, so it cannot discard
        // a fuller page the person already has loaded.
        var state = try hydrated()
        let threadId = try XCTUnwrap(state.bots.first?.threadId)

        // "Open the chat": loadInitialMessages's own merge path, on top of
        // whatever the initial fixture hydrate already seeded for this
        // thread (the fixture is not necessarily empty — merge, not a
        // literal count, is the invariant under test).
        let fullPage = (0..<50).map { message("full-\($0)", at: Double($0) + 1000) }
        state.merge(ThreadPage(messages: fullPage, hasMore: true), intoThread: threadId)
        let loadedCount = state.transcript(forThread: threadId).count
        XCTAssertGreaterThanOrEqual(loadedCount, 50)

        // A mid-session hydrate arrives with only the newest-message stub —
        // exactly what `fleet(messages: 1)` returns.
        var stub = try fleet()
        let stubIndex = try XCTUnwrap(stub.bots.firstIndex { $0.threadId == threadId })
        stub.bots[stubIndex].messages = [message("full-49", at: 1049)]
        stub.bots[stubIndex].hasMore = true
        state.hydrate(stub)

        XCTAssertEqual(
            state.transcript(forThread: threadId).count, loadedCount,
            "a one-message stub hydrate must merge into, not replace, an already-loaded thread"
        )
    }

    func testPendingApprovalsFindsANonTipCardAfterTheBackfillMerge() throws {
        // #1660: hydration carries one message per thread, so a thread
        // whose unanswered card is not its newest message contributes
        // nothing to pendingApprovals until its first page is merged —
        // which is what Session.backfillStubThreads does, per stub
        // thread, when the chat list goes live.
        var state = try hydrated()
        let threadId = try XCTUnwrap(state.bots.first?.threadId)
        func card(_ id: String, at: Double) -> Message {
            var message = Message(id: id, role: .bot, kind: .options, at: at)
            message.card = OptionCard(
                title: "Approval needed", subtitle: "rm -rf ./build", options: ["Allow", "Deny"],
                answered: nil, dismissed: nil, requestId: "r-\(id)", tool: "Bash",
                held: nil, allowKey: "Bash:rm"
            )
            return message
        }
        // The stub: only the tip is held, and the tip is not the card.
        state.messages[threadId] = [message("tip", at: 10)]
        XCTAssertFalse(
            state.pendingApprovals.contains { $0.threadId == threadId },
            "a stub thread cannot surface an approval it has not loaded"
        )
        // The backfill merge: the first page carries the older card.
        state.merge(
            ThreadPage(messages: [card("card", at: 5), message("tip", at: 10)], hasMore: true),
            intoThread: threadId
        )
        XCTAssertEqual(
            state.pendingApprovals.filter { $0.threadId == threadId }.map(\.message.id),
            ["card"]
        )
    }

    func testRehydrateWithNoMessagesFieldLeavesExistingScrollbackUntouched() throws {
        var state = try hydrated()
        let threadId = try XCTUnwrap(state.bots.first?.threadId)
        let before = state.transcript(forThread: threadId)
        XCTAssertFalse(before.isEmpty)

        // A response shape that omits `messages` entirely for a bot that
        // still exists — decodes to `nil`, not `[]` — must never be read as
        // "this thread now has zero messages".
        let json = #"""
        {
          "bots": [
            {
              "id": "4f254cf4-98c5-45ca-907e-967e2bbcb8ac",
              "threadId": "\#(threadId)",
              "name": "Pesto",
              "title": "",
              "description": "",
              "notifications": true,
              "color": "green",
              "unread": true,
              "modelSelection": { "instanceId": "", "model": "" },
              "createdAt": 1786742441013
            }
          ],
          "groups": []
        }
        """#
        let noMessagesField = try JSONDecoder().decode(Fleet.self, from: Data(json.utf8))

        state.hydrate(noMessagesField)

        XCTAssertEqual(state.transcript(forThread: threadId), before)
    }

    func testRehydrateDropsScrollbackOnlyForAThreadNoLongerInTheFleet() throws {
        var state = try hydrated()
        let deletedThreadId = "thread-deleted-elsewhere"
        state.apply(.message(threadId: deletedThreadId, message: message("orphan-1")))
        XCTAssertFalse(state.transcript(forThread: deletedThreadId).isEmpty)

        state.hydrate(try fleet())

        XCTAssertTrue(
            state.transcript(forThread: deletedThreadId).isEmpty,
            "a thread absent from the fresh roster is the one real reset signal a hydrate carries today"
        )
        XCTAssertNil(state.hasMore[deletedThreadId])
    }

    func testConflictRefreshSnapshotCannotOverwriteAConcurrentStreamFrame() throws {
        var state = try hydrated()
        let staleSnapshot = try fleet()
        let token = state.hydrationToken
        let threadId = try XCTUnwrap(state.bots.first?.threadId)
        state.apply(.message(threadId: threadId, message: message("newer-frame", text: "arrived live")))

        XCTAssertFalse(state.hydrate(staleSnapshot, ifUnchangedSince: token))
        XCTAssertEqual(state.transcript(forThread: threadId).last?.id, "newer-frame")
    }

    func testPairingResetInvalidatesAnOldSnapshotTokenEvenAtTheSameRevision() throws {
        var state = CompanionState()
        let oldToken = state.hydrationToken
        state = CompanionState()

        XCTAssertFalse(state.hydrate(try fleet(), ifUnchangedSince: oldToken))
        XCTAssertTrue(state.bots.isEmpty)
    }

    func testHelloDoesNotInvalidateAnOtherwiseCurrentSnapshot() throws {
        var state = try hydrated()
        let token = state.hydrationToken
        state.apply(.hello(cursor: "stream:4", resumed: false))

        XCTAssertTrue(state.hydrate(try fleet(), ifUnchangedSince: token))
    }

    // MARK: - Messages

    func testAppendsAndPatchesInPlace() throws {
        var state = try hydrated()
        let threadId = try XCTUnwrap(state.bots.first).threadId
        let before = state.transcript(forThread: threadId).count

        state.apply(.message(threadId: threadId, message: message("new-1")))
        XCTAssertEqual(state.transcript(forThread: threadId).count, before + 1)

        var patched = message("new-1")
        patched.text = "edited"
        state.apply(.messagePatch(threadId: threadId, message: patched))
        XCTAssertEqual(state.transcript(forThread: threadId).count, before + 1, "a patch must not append")
        XCTAssertEqual(state.transcript(forThread: threadId).last?.text, "edited")
    }

    func testAReplayedMessageDoesNotAppearTwice() throws {
        // resuming redelivers whatever was in flight when the socket died
        var state = try hydrated()
        let threadId = try XCTUnwrap(state.bots.first).threadId
        let before = state.transcript(forThread: threadId).count

        state.apply(.message(threadId: threadId, message: message("dupe")))
        state.apply(.message(threadId: threadId, message: message("dupe")))
        XCTAssertEqual(state.transcript(forThread: threadId).count, before + 1)
    }

    func testScrollbackPrependsWithoutDuplicating() throws {
        var state = CompanionState()
        state.messages["t1"] = [message("c"), message("d")]
        state.prepend(ThreadPage(messages: [message("a"), message("b"), message("c")], hasMore: true), toThread: "t1")

        XCTAssertEqual(state.transcript(forThread: "t1").map(\.id), ["a", "b", "c", "d"])
        XCTAssertEqual(state.hasMore["t1"], true)
    }

    func testSearchWindowMergesAndOrdersWithoutDuplicating() {
        var state = CompanionState()
        state.messages["t1"] = [message("d", at: 4), message("e", at: 5)]
        state.merge(
            ThreadPage(messages: [message("b", at: 2), message("c", at: 3), message("d", at: 4)], hasMore: true),
            intoThread: "t1"
        )
        XCTAssertEqual(state.transcript(forThread: "t1").map(\.id), ["b", "c", "d", "e"])
        XCTAssertEqual(state.hasMore["t1"], true)
    }

    func testBusySendChipShowsUntilDrainAndDoesNotStayAfterQueueIdLands() throws {
        var state = try hydrated()
        let threadId = try XCTUnwrap(state.bots.first).threadId
        let before = state.visibleTranscript(forThread: threadId).count

        state.rememberPendingQueued(threadId: threadId, queueId: "q-busy", text: "later")
        let visible = state.visibleTranscript(forThread: threadId)
        XCTAssertEqual(visible.count, before + 1)
        XCTAssertEqual(visible.last?.text, "later")
        XCTAssertEqual(visible.last?.queued, true)
        XCTAssertEqual(visible.last?.queueId, "q-busy")
        XCTAssertEqual(state.transcript(forThread: threadId).count, before, "steer-queue is not in messages[] yet")

        var drained = message("real-1", text: "later")
        drained.queueId = "q-busy"
        state.apply(.message(threadId: threadId, message: drained))
        XCTAssertNil(state.pendingQueued[threadId])
        XCTAssertEqual(state.visibleTranscript(forThread: threadId).last?.id, "real-1")
        XCTAssertNotEqual(state.visibleTranscript(forThread: threadId).last?.queued, true)
    }

    func testDrainFrameBeforePOSTContinuationDoesNotResurrectTheChip() throws {
        var state = try hydrated()
        let threadId = try XCTUnwrap(state.bots.first).threadId
        var drained = message("real-1", text: "later")
        drained.queueId = "q-race"
        state.apply(.message(threadId: threadId, message: drained))
        state.rememberPendingQueued(threadId: threadId, queueId: "q-race", text: "later")
        XCTAssertNil(state.pendingQueued[threadId])
    }

    func testCancelRemovesThePendingChip() throws {
        var state = try hydrated()
        let threadId = try XCTUnwrap(state.bots.first).threadId
        state.rememberPendingQueued(threadId: threadId, queueId: "q-1", text: "nope")
        state.cancelPendingQueued(threadId: threadId, queueId: "q-1")
        XCTAssertFalse(state.visibleTranscript(forThread: threadId).contains { $0.queueId == "q-1" })
    }

    func testIdleSendShowsABubbleUntilTheRealRowLands() throws {
        var state = try hydrated()
        let threadId = try XCTUnwrap(state.bots.first).threadId
        let before = state.visibleTranscript(forThread: threadId).count

        state.rememberPendingSend(threadId: threadId, id: "local-1", text: "hello from me", queued: false)
        let visible = state.visibleTranscript(forThread: threadId)
        XCTAssertEqual(visible.count, before + 1)
        XCTAssertEqual(visible.last?.text, "hello from me")
        XCTAssertNotEqual(visible.last?.queued, true)

        state.apply(.message(threadId: threadId, message: message("real-idle", text: "hello from me")))
        XCTAssertNil(state.pendingQueued[threadId])
        XCTAssertEqual(state.visibleTranscript(forThread: threadId).last?.id, "real-idle")
    }

    func testIdlePendingPromotesToQueuedChipOn202() throws {
        var state = try hydrated()
        let threadId = try XCTUnwrap(state.bots.first).threadId
        state.rememberPendingSend(threadId: threadId, id: "local-2", text: "later", queued: false)
        state.promotePendingSend(threadId: threadId, from: "local-2", to: "q-from-202")
        let last = try XCTUnwrap(state.visibleTranscript(forThread: threadId).last)
        XCTAssertEqual(last.queueId, "q-from-202")
        XCTAssertEqual(last.queued, true)
        XCTAssertEqual(last.text, "later")
    }

    func testReplayedUserMessageDoesNotEatALaterPendingSend() throws {
        var state = try hydrated()
        let threadId = try XCTUnwrap(state.bots.first).threadId
        state.apply(.message(threadId: threadId, message: message("u1", text: "hello")))
        state.rememberPendingSend(threadId: threadId, id: "local-3", text: "hello", queued: false)
        state.apply(.message(threadId: threadId, message: message("u1", text: "hello")))
        XCTAssertEqual(state.visibleTranscript(forThread: threadId).filter { $0.text == "hello" }.count, 2)
    }

    func testHydrateRetiresIdlePendingWhenTheRealRowIsAlreadyThere() throws {
        var state = try hydrated()
        let bot = try XCTUnwrap(state.bots.first)
        state.rememberPendingSend(threadId: bot.threadId, id: "local-h", text: "already in", queued: false)
        var snapshot = try fleet()
        var hydratedBot = try XCTUnwrap(snapshot.bots.first { $0.id == bot.id })
        hydratedBot.messages = (hydratedBot.messages ?? []) + [message("from-server", text: "already in")]
        snapshot = Fleet(
            bots: snapshot.bots.map { $0.id == bot.id ? hydratedBot : $0 },
            groups: snapshot.groups
        )
        state.hydrate(snapshot)
        XCTAssertFalse((state.pendingQueued[bot.threadId] ?? []).contains { $0.queueId == "local-h" })
        XCTAssertTrue(state.transcript(forThread: bot.threadId).contains { $0.id == "from-server" })
    }

    func testHydrateKeepsBusyPendingWhenOnlySameTextLanded() throws {
        var state = try hydrated()
        let bot = try XCTUnwrap(state.bots.first)
        state.rememberPendingSend(threadId: bot.threadId, id: "q-busy-h", text: "same text", queued: true)
        var snapshot = try fleet()
        var hydratedBot = try XCTUnwrap(snapshot.bots.first { $0.id == bot.id })
        // A different same-text user row (no queueId) landed while offline.
        hydratedBot.messages = (hydratedBot.messages ?? []) + [message("other-send", text: "same text")]
        snapshot = Fleet(
            bots: snapshot.bots.map { $0.id == bot.id ? hydratedBot : $0 },
            groups: snapshot.groups
        )
        state.hydrate(snapshot)
        XCTAssertTrue((state.pendingQueued[bot.threadId] ?? []).contains { $0.queueId == "q-busy-h" })

        // Its own drained row (stamped with the queueId) retires it.
        var drained = message("drained", text: "same text")
        drained.queueId = "q-busy-h"
        hydratedBot.messages = (hydratedBot.messages ?? []) + [drained]
        snapshot = Fleet(
            bots: snapshot.bots.map { $0.id == bot.id ? hydratedBot : $0 },
            groups: snapshot.groups
        )
        state.hydrate(snapshot)
        XCTAssertFalse((state.pendingQueued[bot.threadId] ?? []).contains { $0.queueId == "q-busy-h" })
    }

    func testPendingOptimisticAtStaysStableAcrossVisibleTranscript() {
        var state = CompanionState()
        let threadId = "t-pending-at"
        state.rememberPendingSend(threadId: threadId, id: "local-1", text: "old ask", queued: false)
        let first = state.pendingQueued[threadId]!.first!.at
        let visibleA = state.visibleTranscript(forThread: threadId)
        // Simulate time passing without reminting the stamp.
        Thread.sleep(forTimeInterval: 0.05)
        let visibleB = state.visibleTranscript(forThread: threadId)
        XCTAssertEqual(visibleA.last?.at, first)
        XCTAssertEqual(visibleB.last?.at, first)
        XCTAssertEqual(visibleA.last?.text, "old ask")
    }

    func testConsumePendingMatchingTextLeavesBusyChipForQueueId() {
        var state = CompanionState()
        let threadId = "t-pending-busy"
        state.rememberPendingSend(threadId: threadId, id: "q-busy", text: "same text", queued: true)
        state.consumePendingMatchingText(threadId: threadId, text: "same text")
        XCTAssertEqual(state.pendingQueued[threadId]?.map(\.queueId), ["q-busy"])
        state.consumePendingQueued(threadId: threadId, queueId: "q-busy")
        XCTAssertNil(state.pendingQueued[threadId])
    }

    func testQueuedSendKeepsRawTextAndAttachmentsForEditRestore() throws {
        var state = CompanionState()
        let threadId = "t-queued-edit"
        let attachment = PendingChatAttachment(name: "shot.png", mime: "image/png", data: Data("x".utf8))
        let composed = ChatAttachments.composeMessage(
            text: "check this",
            attachments: [ChatPromptAttachment(kind: .image, path: "/tmp/shot.png")]
        )
        state.rememberPendingSend(
            threadId: threadId,
            id: "q-edit",
            text: composed,
            queued: true,
            rawText: "check this",
            attachments: [attachment]
        )
        let entry = try XCTUnwrap(state.pendingQueued[threadId]?.first)
        XCTAssertEqual(entry.rawText, "check this")
        XCTAssertEqual(entry.text, composed)
        XCTAssertEqual(entry.attachments.count, 1)
        XCTAssertEqual(entry.attachments.first?.name, "shot.png")
        let restored = entry.rawText ?? entry.text
        let resent = ChatAttachments.composeMessage(
            text: restored,
            attachments: [ChatPromptAttachment(kind: .image, path: "/tmp/shot.png")]
        )
        XCTAssertEqual(resent.components(separatedBy: "<attached-image").count - 1, 1)
    }

    func testLegacyQueuedSendWithoutRawTextRestoresComposedTextWithoutAttachments() {
        let attachment = PendingChatAttachment(name: "shot.png", mime: "image/png", data: Data("x".utf8))
        let composed = ChatAttachments.composeMessage(
            text: "check this",
            attachments: [ChatPromptAttachment(kind: .image, path: "/tmp/shot.png")]
        )
        let entry = QueuedSend(
            queueId: "q-legacy",
            text: composed,
            rawText: nil,
            attachments: [attachment],
            queued: true
        )
        let draft: String
        let restoredAttachments: [PendingChatAttachment]
        if let rawText = entry.rawText {
            draft = rawText
            restoredAttachments = entry.attachments
        } else {
            draft = entry.text
            restoredAttachments = []
        }
        XCTAssertEqual(draft, composed)
        XCTAssertTrue(restoredAttachments.isEmpty)
        let resent = ChatAttachments.composeMessage(
            text: draft,
            attachments: restoredAttachments.map { ChatPromptAttachment(kind: $0.kind, path: "/tmp/shot.png") }
        )
        XCTAssertEqual(resent.components(separatedBy: "<attached-image").count - 1, 1)
    }


    // MARK: - Bots

    func testABotFrameMergesRatherThanWipingTheTranscript() throws {
        // bot frames carry no messages; assigning one would empty the chat
        var state = try hydrated()
        var bot = try XCTUnwrap(state.bots.first)
        let threadId = bot.threadId
        state.apply(.message(threadId: threadId, message: message("keep-me")))
        let count = state.transcript(forThread: threadId).count

        bot.messages = nil
        bot.busy = true
        bot.unread = true
        state.apply(.bot(bot))

        XCTAssertEqual(state.bot(bot.id)?.busy, true)
        XCTAssertEqual(state.transcript(forThread: threadId).count, count)
        XCTAssertNotNil(state.bot(bot.id)?.messages, "the merged bot keeps the transcript it had")
    }

    func testATaskSwitchReplacesTheActiveTranscript() throws {
        var state = try hydrated()
        var bot = try XCTUnwrap(state.bots.first)
        let previousThread = bot.threadId
        state.apply(.message(threadId: previousThread, message: message("old-tail")))

        bot.threadId = "another-task"
        bot.messages = [message("new-root", text: "new task")]
        bot.activeLeafId = "new-root"
        state.apply(.bot(bot))

        XCTAssertEqual(state.bot(bot.id)?.threadId, "another-task")
        XCTAssertEqual(state.transcript(forThread: "another-task").map(\.id), ["new-root"])
        XCTAssertFalse(state.transcript(forThread: "another-task").contains { $0.id == "old-tail" })
    }

    func testVisibleTranscriptFollowsTheActiveBranch() throws {
        var state = try hydrated()
        let bot = try XCTUnwrap(state.bots.first)
        let root = message("root")
        var first = message("first", at: 2)
        first.parentId = root.id
        var fork = message("fork", at: 3)
        fork.parentId = root.id
        var tail = message("tail", at: 4)
        tail.parentId = fork.id
        state.messages[bot.threadId] = [root, first, fork, tail]

        state.apply(.thread(threadId: bot.threadId, activeLeafId: tail.id))
        XCTAssertEqual(state.visibleTranscript(forThread: bot.threadId).map(\.id), ["root", "fork", "tail"])
    }

    /// The chat list resolves the leaf from the bot it already holds
    /// (BOTFLEET-3R); that must match the roster-scanning reader.
    func testLeafAwareVisibleTranscriptMatchesTheRosterLookup() throws {
        var state = try hydrated()
        let bot = try XCTUnwrap(state.bots.first)
        let root = message("root")
        var first = message("first", at: 2)
        first.parentId = root.id
        var fork = message("fork", at: 3)
        fork.parentId = root.id
        state.messages[bot.threadId] = [root, first, fork]
        state.apply(.thread(threadId: bot.threadId, activeLeafId: fork.id))
        let live = try XCTUnwrap(state.bot(bot.id))

        XCTAssertEqual(
            state.visibleTranscript(forThread: bot.threadId, activeLeafId: live.activeLeafId).map(\.id),
            state.visibleTranscript(forThread: bot.threadId).map(\.id)
        )
        XCTAssertEqual(
            state.visibleTranscript(forThread: bot.threadId, activeLeafId: live.activeLeafId).map(\.id),
            ["root", "fork"]
        )

        state.messages["room-thread"] = [message("r1"), message("r2", at: 2)]
        XCTAssertEqual(
            state.visibleTranscript(forThread: "room-thread", activeLeafId: nil).map(\.id),
            state.visibleTranscript(forThread: "room-thread").map(\.id)
        )
    }

    func testVersionsAreUserMessagesWithTheSameParent() {
        var state = CompanionState()
        let root = message("root")
        var first = message("first", at: 2)
        first.parentId = root.id
        var second = message("second", at: 3)
        second.parentId = root.id
        var reply = message("reply", at: 4)
        reply.role = .bot
        reply.parentId = root.id
        state.messages["t1"] = [root, second, reply, first]

        XCTAssertEqual(state.versions(of: first, inThread: "t1").map(\.id), ["first", "second"])
    }

    func testMessageAppendMovesTheLeafAndBranchSwitchClearsLiveText() throws {
        var state = try hydrated()
        let bot = try XCTUnwrap(state.bots.first)
        state.apply(.runtime(RuntimeEvent(
            type: "content.delta", threadId: bot.threadId, delta: "old branch", streamKind: "assistant_text"
        )))
        state.apply(.thread(threadId: bot.threadId, activeLeafId: "other"))
        XCTAssertNil(state.streaming[bot.threadId])

        state.apply(.message(threadId: bot.threadId, message: message("latest")))
        XCTAssertEqual(state.bot(bot.id)?.activeLeafId, "latest")
    }

    func testDeletingABotTakesItsTranscriptWithIt() throws {
        var state = try hydrated()
        let bot = try XCTUnwrap(state.bots.first)
        state.apply(.botDeleted(botId: bot.id))

        XCTAssertNil(state.bot(bot.id))
        XCTAssertTrue(state.transcript(forThread: bot.threadId).isEmpty)
        XCTAssertNil(state.hasMore[bot.threadId])
    }

    func testAnUnknownBotFrameAddsIt() throws {
        var state = CompanionState()
        var bot = try XCTUnwrap(try hydrated().bots.first)
        bot.id = "brand-new"
        bot.threadId = "brand-new-thread"
        state.apply(.bot(bot))
        XCTAssertEqual(state.bots.count, 1)
        XCTAssertNotNil(state.messages["brand-new-thread"])
    }

    // MARK: - Approvals

    func testPendingApprovalsAreTheUnansweredOnesNewestFirst() throws {
        var state = try hydrated()
        let firstThread = try XCTUnwrap(state.bots.first?.threadId)
        let secondThread = try XCTUnwrap(state.rooms.first?.threadId)
        func card(_ id: String, at: Double, requestId: String?, answered: String? = nil) -> Message {
            var message = Message(id: id, role: .bot, kind: .options, at: at)
            message.card = OptionCard(
                title: "Approval needed", subtitle: "rm -rf ./build", options: ["Allow", "Deny"],
                answered: answered, dismissed: nil, requestId: requestId, tool: "Bash",
                held: nil, allowKey: "Bash:rm"
            )
            return message
        }
        state.messages[firstThread] = [
            card("old", at: 1, requestId: "r1"),
            card("answered", at: 2, requestId: "r2", answered: "Allow"),
            card("history", at: 3, requestId: nil),
        ]
        state.messages[secondThread] = [card("new", at: 9, requestId: "r3")]

        let pending = state.pendingApprovals
        XCTAssertEqual(pending.map(\.message.id), ["new", "old"])
        XCTAssertEqual(pending.first?.threadId, secondThread)
    }

    /// BOTFLEET-30: `pendingApprovals` resolves each bot's leaf directly
    /// rather than via `bot(forThread:)`, and must still honor the branch.
    func testNativeConversationKeepsImportedMessagesAcrossParentlessLiveRepliesAndRehydration() throws {
        let saved = try fleet()
        var snapshot = try JSONDecoder().decode(
            Fleet.self, from: Data(#"{"usesChronologicalTranscript":true}"#.utf8)
        )
        snapshot.bots = saved.bots
        snapshot.groups = saved.groups
        let bot = try XCTUnwrap(snapshot.bots.first)
        let initial = message("imported-prompt", at: 1)
        var earlierReply = message("imported-reply", at: 2)
        earlierReply.role = .bot
        earlierReply.parentId = initial.id
        let followUp = message("live-prompt", at: 3)
        var latestReply = message("live-reply", at: 4)
        latestReply.role = .bot
        snapshot.bots[0].messages = [initial, earlierReply]
        snapshot.bots[0].activeLeafId = earlierReply.id
        var state = CompanionState()
        state.hydrate(snapshot)

        state.apply(.message(threadId: bot.threadId, message: followUp))
        state.apply(.message(threadId: bot.threadId, message: latestReply))
        var idle = snapshot.bots[0]
        idle.messages = nil
        idle.busy = false
        state.apply(.bot(idle))
        state.apply(.thread(threadId: bot.threadId, activeLeafId: latestReply.id))

        let expected = [initial.id, earlierReply.id, followUp.id, latestReply.id]
        XCTAssertEqual(state.visibleTranscript(forThread: bot.threadId).map(\.id), expected)
        XCTAssertEqual(state.bot(bot.id)?.activeLeafId, earlierReply.id)
        XCTAssertTrue(state.versions(of: followUp, inThread: bot.threadId).isEmpty)

        snapshot.bots[0].messages = [latestReply]
        state.hydrate(snapshot)
        XCTAssertEqual(state.visibleTranscript(forThread: bot.threadId).map(\.id), expected)

        var harness = saved
        harness.bots[0].messages = [initial, earlierReply, followUp, latestReply]
        harness.bots[0].activeLeafId = earlierReply.id
        state.hydrate(harness)
        XCTAssertEqual(state.visibleTranscript(forThread: bot.threadId).map(\.id), [initial.id, earlierReply.id])
    }

    func testPairingCacheKeepsOverlappingBotAndRoomHistoryAndQueuesSeparate() throws {
        var mac = try fleet()
        var server = mac
        let botThread = try XCTUnwrap(mac.bots.first?.threadId)
        let roomThread = try XCTUnwrap(mac.groups.first?.threadId)
        let macBotMessage = message("mac-bot", at: 1)
        let macRoomMessage = message("mac-room", at: 2)
        let serverBotMessage = message("server-bot", at: 3)
        let serverRoomMessage = message("server-room", at: 4)
        mac.bots[0].messages = [macBotMessage]
        mac.bots[0].hasMore = false
        mac.groups[0].messages = [macRoomMessage]
        server.bots[0].messages = [serverBotMessage]
        server.groups[0].messages = [serverRoomMessage]

        var cache = CompanionHostStateCache()
        var state = CompanionState()
        state.hydrate(mac)
        state.rememberPendingQueued(threadId: botThread, queueId: "shared-queue", text: "Mac follow-up")
        state.cursor = "mac:20"
        state.streaming[botThread] = "Mac partial reply"
        state.reasoning[roomThread] = "Mac partial reasoning"
        state.loadingThread["retained-in-flight"] = true
        state.loadedThread["retained-loaded"] = true

        state = cache.activate(pairingID: "mac", parking: state, for: "mac")
        XCTAssertEqual(state.cursor, "mac:20")
        XCTAssertEqual(state.streaming[botThread], "Mac partial reply")
        XCTAssertEqual(state.pendingQueued[botThread]?.map(\.text), ["Mac follow-up"])

        state = cache.activate(pairingID: "server", parking: state, for: "mac")
        XCTAssertNil(state.cursor)
        XCTAssertTrue(state.transcript(forThread: botThread).isEmpty)
        XCTAssertTrue(state.transcript(forThread: roomThread).isEmpty)
        XCTAssertNil(state.pendingQueued[botThread])
        state.hydrate(server)
        state.rememberPendingQueued(threadId: botThread, queueId: "shared-queue", text: "Server follow-up")
        state.cursor = "server:50"
        XCTAssertEqual(state.transcript(forThread: botThread), [serverBotMessage])
        XCTAssertEqual(state.transcript(forThread: roomThread), [serverRoomMessage])

        state = cache.activate(pairingID: "mac", parking: state, for: "server")
        let latest = message("mac-newest", at: 5)
        mac.bots[0].messages = [latest]
        state.hydrate(mac)
        state.mergeLatestPage(ThreadPage(messages: [latest], hasMore: true), intoThread: botThread)
        XCTAssertEqual(state.transcript(forThread: botThread), [macBotMessage, latest])
        XCTAssertEqual(state.hasMore[botThread], false)
        XCTAssertEqual(state.transcript(forThread: roomThread), [macRoomMessage])
        XCTAssertEqual(state.pendingQueued[botThread]?.map(\.text), ["Mac follow-up"])
        XCTAssertNil(state.cursor)
        XCTAssertTrue(state.streaming.isEmpty)
        XCTAssertTrue(state.reasoning.isEmpty)
        XCTAssertTrue(state.loadingThread.isEmpty)
        XCTAssertEqual(state.loadedThread["retained-loaded"], true)

        state = cache.activate(pairingID: "server", parking: state, for: "mac")
        XCTAssertEqual(state.transcript(forThread: botThread), [serverBotMessage])
        XCTAssertEqual(state.transcript(forThread: roomThread), [serverRoomMessage])
        XCTAssertEqual(state.pendingQueued[botThread]?.map(\.text), ["Server follow-up"])
        XCTAssertNil(state.cursor)

        // An unpaired host's active state is discarded, as is a parked
        // state when its pairing is removed.
        state = cache.activate(pairingID: "mac", parking: state, for: nil)
        XCTAssertTrue(cache.activate(pairingID: "server", parking: state, for: "mac").messages.isEmpty)
        cache.forget(pairingID: "mac")
        XCTAssertTrue(cache.activate(pairingID: "mac", parking: CompanionState(), for: nil).messages.isEmpty)
    }

    func testUnconfirmedSendRequiresExactReceiptEvidence() throws {
        let sample = try fleet()
        let threadID = try XCTUnwrap(sample.bots.first?.threadId)
        var state = CompanionState()
        state.hydrate(sample)
        state.rememberPendingSend(
            threadId: threadID, id: "local-nonce", text: "same text", queued: false, delivery: .unconfirmed
        )

        let other = message("another-send", text: "same text")
        state.apply(.message(threadId: threadID, message: other))
        var snapshot = sample
        snapshot.bots[0].messages = [other]
        state.hydrate(snapshot)
        XCTAssertEqual(state.pendingQueued[threadID]?.map(\.delivery), [.unconfirmed])

        let receipt = message("local-nonce", text: "same text")
        state.apply(.message(threadId: threadID, message: receipt))
        XCTAssertNil(state.pendingQueued[threadID])
    }

    func testEarlyNonceReceiptWinsOverLateFailureForTheExactUserSend() throws {
        let threadID = "the-senders-thread"
        let nonce = UUID()
        let otherNonce = UUID()
        var state = CompanionState()
        let pending = try XCTUnwrap(state.rememberPendingSend(
            threadId: threadID, id: nonce.uuidString, text: "same words", queued: false,
            delivery: .awaitingReceipt, clientNonce: nonce
        ))
        let otherPending = try XCTUnwrap(state.rememberPendingSend(
            threadId: threadID, id: otherNonce.uuidString, text: "same words", queued: false,
            delivery: .awaitingReceipt, clientNonce: otherNonce
        ))

        let data = Data("""
        {"kind":"message","seq":42,"threadId":"\(threadID)","message":{
          "id":"server-row","role":"user","kind":"text","at":234,"text":"same words","clientNonce":"\(nonce.uuidString.lowercased())"
        }}
        """.utf8)
        let reply = try JSONDecoder().decode(StreamFrame.self, from: data)
        guard case let .message(reportedThreadID, receipt) = reply.frame else {
            return XCTFail("Expected a settled user message frame")
        }
        XCTAssertEqual(reportedThreadID, threadID)
        XCTAssertEqual(receipt.clientNonce, nonce)
        state.apply(.message(threadId: "another-thread", message: receipt))
        var bot = receipt
        bot.id = "bot-row"
        bot.role = .bot
        state.apply(.message(threadId: threadID, message: bot))
        state.apply(.message(threadId: threadID, message: message("legacy-same-text", text: "same words")))
        XCTAssertEqual(state.pendingQueued[threadID], [pending, otherPending])

        state.apply(reply)
        XCTAssertEqual(state.pendingQueued[threadID], [otherPending])
        // The transcript can be paged out before the POST comes back.
        state.messages.removeValue(forKey: threadID)
        var rejected = state
        XCTAssertEqual(rejected.settlePendingSend(
            .rejected, pending: pending, threadId: threadID, priorUserMessageIDs: []
        ), .accepted(queueID: nil))
        XCTAssertEqual(state.settlePendingSend(
            SendDelivery(failure: APIError.transport("fixture response lost")), pending: pending,
            threadId: threadID, priorUserMessageIDs: []
        ), .accepted(queueID: nil))
        XCTAssertEqual(state.pendingQueued[threadID], [otherPending])
    }

    func testAnUnknownHostKeepsAnAmbiguousSendUntilItsNativeIDArrives() throws {
        let nonce = UUID()
        let threadID = "legacy-thread"
        var state = CompanionState()
        let pending = try XCTUnwrap(state.rememberPendingSend(
            threadId: threadID, id: nonce.uuidString, text: "same words", queued: false,
            delivery: .awaitingReceipt, clientNonce: nonce
        ))
        state.apply(.message(threadId: threadID, message: message("legacy-other-id", text: "same words")))
        XCTAssertEqual(state.settlePendingSend(
            .unconfirmed, pending: pending, threadId: threadID, priorUserMessageIDs: []
        ), .unconfirmed)
        XCTAssertEqual(state.pendingQueued[threadID]?.first?.delivery, .unconfirmed)
        let legacyReceipt = message(nonce.uuidString, text: "same words")
        XCTAssertNil(legacyReceipt.clientNonce)
        state.apply(.message(threadId: threadID, message: legacyReceipt))
        XCTAssertNil(state.pendingQueued[threadID])
    }

    func testMatchingAcknowledgementDisablesTextFallbackBeforeAndAfterTheResponse() throws {
        let sample = try fleet()
        let threadID = try XCTUnwrap(sample.bots.first?.threadId)
        let nonce = UUID()
        var state = CompanionState()
        state.hydrate(sample)
        state.apply(.message(threadId: threadID, message: message("foreign-before-send", text: "same words")))
        let priorIDs = Set(state.transcript(forThread: threadID).map(\.id))
        let pending = try XCTUnwrap(state.rememberPendingSend(
            threadId: threadID, id: nonce.uuidString, text: "same words", queued: false,
            delivery: .awaitingReceipt, clientNonce: nonce
        ))
        state.apply(.message(threadId: threadID, message: message("foreign-before-ack", text: "same words")))
        let receipt = try JSONDecoder().decode(SendMessageResult.self, from: Data("""
        {"ok":true,"clientNonce":"\(nonce.uuidString.lowercased())"}
        """.utf8))
        let outcome = SendDelivery(receipt: receipt, threadID: threadID, clientNonce: nonce)
        XCTAssertEqual(state.settlePendingSend(
            outcome, pending: pending, threadId: threadID, priorUserMessageIDs: priorIDs
        ), .accepted(queueID: nil, requiresExactReceipt: true))
        XCTAssertEqual(state.pendingQueued[threadID]?.first?.delivery, .confirmedByNonce)

        state.apply(.message(threadId: threadID, message: message("foreign-after-ack", text: "same words")))
        var snapshot = sample
        snapshot.bots[0].messages = [message("foreign-on-hydrate", text: "same words")]
        state.hydrate(snapshot)
        XCTAssertEqual(state.pendingQueued[threadID]?.first?.delivery, .confirmedByNonce)

        var landed = message("actual-submission", text: "same words")
        landed.clientNonce = nonce
        state.apply(.message(threadId: threadID, message: landed))
        XCTAssertNil(state.pendingQueued[threadID])
    }

    func testMismatchedAcknowledgementRemainsAmbiguousUntilExactTranscriptProof() throws {
        let threadID = "original-thread"
        let nonce = UUID()
        var state = CompanionState()
        let pending = try XCTUnwrap(state.rememberPendingSend(
            threadId: threadID, id: nonce.uuidString, text: "same words", queued: false,
            delivery: .awaitingReceipt, clientNonce: nonce
        ))
        let receipt = try JSONDecoder().decode(SendMessageResult.self, from: Data("""
        {"ok":true,"queued":true,"queueId":"other-queue","clientNonce":"\(UUID().uuidString)"}
        """.utf8))
        let outcome = SendDelivery(receipt: receipt, threadID: threadID, clientNonce: nonce)
        XCTAssertEqual(state.settlePendingSend(
            outcome, pending: pending, threadId: threadID, priorUserMessageIDs: []
        ), .unconfirmed)
        state.apply(.message(threadId: threadID, message: message("foreign-after-mismatch", text: "same words")))
        XCTAssertEqual(state.pendingQueued[threadID]?.first?.delivery, .unconfirmed)
        XCTAssertEqual(state.pendingQueued[threadID]?.first?.queueId, nonce.uuidString)

        var landed = message("actual-submission", text: "same words")
        landed.clientNonce = nonce
        state.mergeLatestPage(ThreadPage(messages: [landed], hasMore: false), intoThread: threadID)
        XCTAssertNil(state.pendingQueued[threadID])
    }

    func testAnAcceptedLegacyHostStillRetiresTheMatchingNewText() throws {
        let threadID = "legacy-confirmed-thread"
        let nonce = UUID()
        var state = CompanionState()
        let pending = try XCTUnwrap(state.rememberPendingSend(
            threadId: threadID, id: nonce.uuidString, text: "legacy accepted", queued: false,
            delivery: .awaitingReceipt, clientNonce: nonce
        ))
        state.apply(.message(threadId: threadID, message: message("legacy-confirmed", text: "legacy accepted")))
        let receipt = try JSONDecoder().decode(SendMessageResult.self, from: Data(#"{"ok":true}"#.utf8))
        XCTAssertNil(receipt.clientNonce)
        let outcome = SendDelivery(receipt: receipt, threadID: threadID, clientNonce: nonce)
        XCTAssertEqual(state.settlePendingSend(
            outcome, pending: pending, threadId: threadID, priorUserMessageIDs: []
        ), .accepted(queueID: nil))
        XCTAssertNil(state.pendingQueued[threadID])
    }

    func testQueuePromotionPreservesTheNonceAndScopesLegacyQueueEvidence() throws {
        let nonce = UUID()
        let threadID = "queued-thread"
        var state = CompanionState()
        let pending = try XCTUnwrap(state.rememberPendingSend(
            threadId: threadID, id: nonce.uuidString, text: "add this later", queued: false,
            delivery: .awaitingReceipt, clientNonce: nonce
        ))
        var otherThread = message("other-user", text: "add this later")
        otherThread.queueId = "older-host-queue"
        state.apply(.message(threadId: "other-thread", message: otherThread))
        let receiptBody = try JSONDecoder().decode(SendMessageResult.self, from: Data("""
        {"ok":true,"queued":true,"queueId":"older-host-queue","clientNonce":"\(nonce.uuidString)"}
        """.utf8))
        XCTAssertEqual(state.settlePendingSend(
            SendDelivery(receipt: receiptBody, threadID: threadID, clientNonce: nonce),
            pending: pending, threadId: threadID, priorUserMessageIDs: []
        ), .accepted(queueID: "older-host-queue", requiresExactReceipt: true))
        XCTAssertEqual(state.pendingQueued[threadID]?.first?.queueId, "older-host-queue")
        XCTAssertEqual(state.pendingQueued[threadID]?.first?.clientNonce, nonce)
        XCTAssertEqual(state.pendingQueued[threadID]?.first?.delivery, .confirmedByNonce)
        var wrong = message("different-phone", text: "add this later")
        wrong.clientNonce = UUID()
        wrong.queueId = "older-host-queue"
        state.apply(.message(threadId: threadID, message: wrong))
        XCTAssertEqual(state.pendingQueued[threadID]?.count, 1)
        var receipt = message("accepted-user", text: "add this later")
        receipt.clientNonce = nonce
        state.apply(.message(threadId: threadID, message: receipt))
        XCTAssertNil(state.pendingQueued[threadID])
    }

    func testNonceReconcilesFromFleetAndEachTranscriptPage() throws {
        enum Source: CaseIterable {
            case fleetBot, fleetRoom, newest, older, search, retained, streamPatch
        }
        let sample = try fleet()
        let botThreadID = try XCTUnwrap(sample.bots.first?.threadId)
        let roomThreadID = try XCTUnwrap(sample.groups.first?.threadId)
        for source in Source.allCases {
            let threadID = source == .fleetRoom ? roomThreadID : botThreadID
            let nonce = UUID()
            var state = CompanionState()
            state.hydrate(sample)
            state.rememberPendingSend(
                threadId: threadID, id: nonce.uuidString, text: "from this phone", queued: false,
                delivery: .unconfirmed, clientNonce: nonce
            )
            var row = message("landed", text: "from this phone")
            row.clientNonce = nonce
            let page = ThreadPage(messages: [row], hasMore: false)
            switch source {
            case .fleetBot:
                var next = sample
                next.bots[0].messages = [row]
                state.hydrate(next)
            case .fleetRoom:
                var next = sample
                next.groups[0].messages = [row]
                state.hydrate(next)
            case .newest:
                state.mergeLatestPage(page, intoThread: threadID)
            case .older:
                state.prepend(page, toThread: threadID)
            case .search:
                state.merge(page, intoThread: threadID)
            case .retained:
                state.threadTranscriptLoaded(threadId: threadID, messages: page.messages, hasMore: page.hasMore)
            case .streamPatch:
                state.apply(StreamFrame(frame: .messagePatch(threadId: threadID, message: row), seq: 12))
            }
            XCTAssertNil(state.pendingQueued[threadID], "receipt from \(source)")
            XCTAssertTrue(state.transcript(forThread: threadID).contains(row))
        }
    }

    func testEarlyReceiptSettlesOnlyItsParkedOriginPairing() throws {
        let threadID = "shared-thread-id"
        let nonce = UUID()
        var mac = CompanionState()
        let pending = try XCTUnwrap(mac.rememberPendingSend(
            threadId: threadID, id: nonce.uuidString, text: "Mac prompt", queued: false,
            delivery: .awaitingReceipt, clientNonce: nonce
        ))
        var receipt = message("mac-server-row", text: "Mac prompt")
        receipt.clientNonce = nonce
        mac.apply(.message(threadId: threadID, message: receipt))
        var cache = CompanionHostStateCache()
        var server = cache.activate(pairingID: "server", parking: mac, for: "mac")
        let serverPending = try XCTUnwrap(server.rememberPendingSend(
            threadId: threadID, id: nonce.uuidString, text: "Server prompt", queued: false,
            delivery: .awaitingReceipt, clientNonce: nonce
        ))

        cache.updateParkedState(pairingID: "mac") {
            XCTAssertEqual($0.settlePendingSend(
                .unconfirmed, pending: pending, threadId: threadID, priorUserMessageIDs: []
            ), .accepted(queueID: nil))
        }
        XCTAssertEqual(server.pendingQueued[threadID], [serverPending])
        mac = cache.activate(pairingID: "mac", parking: server, for: "server")
        XCTAssertNil(mac.pendingQueued[threadID])
        XCTAssertEqual(mac.transcript(forThread: threadID), [receipt])
    }

    func testFetchedReceiptRetiresOnlyTheMatchingPendingRow() {
        var state = CompanionState()
        state.rememberPendingQueued(threadId: "thread", queueId: "accepted-queue", text: "same text")
        state.rememberPendingSend(
            threadId: "thread", id: "ambiguous-nonce", text: "same text", queued: false, delivery: .unconfirmed
        )
        var delivered = message("landed", text: "same text")
        delivered.queueId = "accepted-queue"
        state.mergeLatestPage(ThreadPage(messages: [delivered], hasMore: false), intoThread: "thread")
        XCTAssertEqual(state.visibleTranscript(forThread: "thread").map(\.id), ["landed", "ambiguous-nonce"])
        XCTAssertEqual(state.pendingQueued["thread"]?.map(\.delivery), [.unconfirmed])
    }

    func testParkedSendUpdateAppliesOnlyToTheOriginPairing() {
        var cache = CompanionHostStateCache()
        var mac = CompanionState()
        mac.rememberPendingSend(threadId: "same-thread", id: "same-local-id", text: "Mac prompt", queued: false)
        var server = cache.activate(pairingID: "server", parking: mac, for: "mac")
        server.rememberPendingSend(
            threadId: "same-thread", id: "same-local-id", text: "Server prompt", queued: false
        )

        cache.updateParkedState(pairingID: "server") {
            XCTFail("The current pairing is outside the parked cache")
            $0.pendingQueued.removeAll()
        }
        cache.updateParkedState(pairingID: "mac") {
            $0.promotePendingSend(threadId: "same-thread", from: "same-local-id", to: "mac-queued")
        }
        XCTAssertEqual(server.pendingQueued["same-thread"]?.map(\.queueId), ["same-local-id"])
        mac = cache.activate(pairingID: "mac", parking: server, for: "server")
        XCTAssertEqual(mac.pendingQueued["same-thread"]?.map(\.queueId), ["mac-queued"])
        XCTAssertEqual(mac.pendingQueued["same-thread"]?.map(\.text), ["Mac prompt"])

        cache.forget(pairingID: "server")
        cache.updateParkedState(pairingID: "server") { _ in
            XCTFail("Forgetting a pairing invalidates its parked send state")
        }
        server = cache.activate(pairingID: "server", parking: mac, for: "mac")
        XCTAssertTrue(server.pendingQueued.isEmpty)
    }

    func testPendingApprovalsOnlyCountTheActiveBranch() throws {
        var state = try hydrated()
        let bot = try XCTUnwrap(state.bots.first)
        func pendingCard(_ id: String, at: Double, parent: String) -> Message {
            var message = Message(id: id, role: .bot, kind: .options, at: at)
            message.parentId = parent
            message.card = OptionCard(
                title: "Approval needed", subtitle: "rm -rf ./build", options: ["Allow", "Deny"],
                answered: nil, dismissed: nil, requestId: "r-\(id)", tool: "Bash",
                held: nil, allowKey: "Bash:rm"
            )
            return message
        }
        let root = message("root")
        let offBranch = pendingCard("off-branch", at: 2, parent: root.id)
        let onBranch = pendingCard("on-branch", at: 3, parent: root.id)
        for threadId in Array(state.messages.keys) { state.messages[threadId] = [] }
        state.messages[bot.threadId] = [root, offBranch, onBranch]

        state.apply(.thread(threadId: bot.threadId, activeLeafId: onBranch.id))
        XCTAssertEqual(state.pendingApprovals.map(\.message.id), ["on-branch"])
        XCTAssertEqual(state.pendingApprovals.first?.threadId, bot.threadId)
    }

    // MARK: - Cursor

    func testTheCursorFollowsTheStreamAndKeepsItsStreamId() {
        var state = CompanionState()
        state.apply(.hello(cursor: "abc12345:7", resumed: true))
        XCTAssertNil(state.cursor, "hello is not committed before its replay or hydration")

        state.resetCursor("abc12345:7")
        XCTAssertEqual(state.cursor, "abc12345:7")

        state.advance(to: 8)
        XCTAssertEqual(state.cursor, "abc12345:8", "the stream id is what stops a stale replay")

        // hello frames carry no seq, and nothing should move without one
        state.advance(to: nil)
        XCTAssertEqual(state.cursor, "abc12345:8")
    }

    func testAdvancingBeforeAnyHelloDoesNothing() {
        var state = CompanionState()
        state.advance(to: 4)
        XCTAssertNil(state.cursor, "without a stream id there is no cursor worth keeping")
    }

    // MARK: - Notifications

    func testNotificationsCollectInOrder() {
        var state = CompanionState()
        let approval = NotificationFrame(
            kind: "approval", botId: "b1", botName: "Scout", threadId: "t1",
            title: "Scout needs approval", body: "rm -rf"
        )
        let done = NotificationFrame(
            kind: "done", botId: "b1", botName: "Scout", threadId: "t1",
            title: "Scout finished", body: "pushed"
        )
        state.apply(.notify(approval))
        state.apply(.notify(done))

        XCTAssertEqual(state.notifications.count, 2)
        XCTAssertTrue(state.notifications[0].isBlocking)
        XCTAssertFalse(state.notifications[1].isBlocking)
    }

    func testNotificationsKeepOnlyARecentWindow() {
        var state = CompanionState()
        for index in 0..<120 {
            state.apply(.notify(NotificationFrame(
                kind: "done", botId: "b1", botName: "Scout", threadId: "t1",
                title: "Done \(index)", body: "body"
            )))
        }
        XCTAssertEqual(state.notifications.count, 100)
        XCTAssertEqual(state.notifications.first?.title, "Done 20")
    }

    func testForegroundBannerSkipsTheThreadAlreadyOnScreen() {
        XCTAssertFalse(NotificationFrame.shouldPresentBanner(threadId: "t1", viewingThreadId: "t1"))
        XCTAssertTrue(NotificationFrame.shouldPresentBanner(threadId: "t1", viewingThreadId: "t2"))
        XCTAssertTrue(NotificationFrame.shouldPresentBanner(threadId: "t1", viewingThreadId: nil))
    }

    // MARK: - Frames with nothing to fold

    func testFramesThisClientIgnoresAreHarmless() throws {
        var state = try hydrated()
        let before = state.bots.count
        state.apply(.screen(botId: "b1", png: "AAAA", mime: "image/png"))
        state.apply(.computer(botId: "b1", state: "provisioning"))
        state.apply(.config)
        state.apply(.runtime(RuntimeEvent(type: "content.delta", threadId: "t1", delta: "hi", streamKind: "assistant_text")))
        state.apply(.unknown(kind: "routine.run"))
        XCTAssertEqual(state.bots.count, before)
    }
}

// MARK: - Live text

/// The harness relays raw provider deltas alongside the settled messages it
/// folds. These pin the handover between the two, which is where every
/// streaming bug in this project's desktop client has lived.
final class StreamingTests: XCTestCase {
    private func delta(_ text: String, thread: String = "t1", kind: String = "assistant_text") -> Frame {
        .runtime(RuntimeEvent(type: "content.delta", threadId: thread, delta: text, streamKind: kind))
    }

    func testDeltasAccumulateIntoLiveText() {
        var state = CompanionState()
        state.apply(delta("Hel"))
        state.apply(delta("lo, "))
        state.apply(delta("world"))
        XCTAssertEqual(state.streaming["t1"], "Hello, world")
    }

    func testReasoningIsKeptApartFromTheAnswer() {
        var state = CompanionState()
        state.apply(delta("thinking…", kind: "reasoning_text"))
        state.apply(delta("the answer"))
        XCTAssertEqual(state.reasoning["t1"], "thinking…")
        XCTAssertEqual(state.streaming["t1"], "the answer")
    }

    func testAnUnknownStreamKindIsDroppedRatherThanGuessedAt() {
        var state = CompanionState()
        state.apply(delta("???", kind: "some_future_kind"))
        XCTAssertNil(state.streaming["t1"])
        XCTAssertNil(state.reasoning["t1"])
    }

    func testASettledReplyReplacesTheLiveText() {
        // The bug this prevents: the live bubble surviving next to the real
        // one, so the tail renders below whatever settled after it and the
        // next turn's deltas append onto a duplicated fragment.
        var state = CompanionState()
        state.apply(delta("partial answer"))
        XCTAssertNotNil(state.streaming["t1"])

        state.apply(.message(threadId: "t1", message: Message(
            id: "m1", role: .bot, kind: .text, at: 1, text: "partial answer, completed"
        )))
        XCTAssertNil(state.streaming["t1"], "the settled message already contains those tokens")
        XCTAssertEqual(state.transcript(forThread: "t1").count, 1)
    }

    func testOnlyASettledBotReplyClearsIt() {
        var state = CompanionState()
        state.apply(delta("mid-answer"))
        // the user's own message, and a tool chip, both land mid-turn
        state.apply(.message(threadId: "t1", message: Message(
            id: "u1", role: .user, kind: .text, at: 1, text: "another question"
        )))
        state.apply(.message(threadId: "t1", message: Message(
            id: "a1", role: .bot, kind: .activity, at: 2
        )))
        XCTAssertEqual(state.streaming["t1"], "mid-answer", "neither of those is the reply")
    }

    func testTheTurnEndingClearsEvenWithoutASettledMessage() {
        // A failed or interrupted turn may never produce one. Leaving the
        // caret blinking forever is the failure mode worth avoiding.
        for ending in ["turn.completed", "turn.failed", "turn.aborted"] {
            var state = CompanionState()
            state.apply(delta("half a sentence"))
            state.apply(.runtime(RuntimeEvent(type: ending, threadId: "t1", delta: nil, streamKind: nil)))
            XCTAssertNil(state.streaming["t1"], "\(ending) should end the live bubble")
        }
    }

    func testThreadsStreamIndependently() {
        var state = CompanionState()
        state.apply(delta("for one", thread: "t1"))
        state.apply(delta("for two", thread: "t2"))
        state.apply(.runtime(RuntimeEvent(type: "turn.completed", threadId: "t1", delta: nil, streamKind: nil)))
        XCTAssertNil(state.streaming["t1"])
        XCTAssertEqual(state.streaming["t2"], "for two", "one bot finishing must not silence another")
    }
}

// MARK: - The computer panel

/// Screen frames are the one thing this client asks the server *not* to send
/// by default — they are hundreds of kilobytes each and arrive every few
/// seconds. These pin the fold; the turning-on is the session's job.
final class ScreenTests: XCTestCase {
    private func frame(_ png: String, bot: String = "b1") -> Frame {
        .screen(botId: bot, png: png, mime: "image/png")
    }

    func testOnlyTheNewestFrameIsKept() {
        // A history of desktop captures is worth nothing and costs megabytes.
        var state = CompanionState()
        state.apply(frame("AAAA"))
        state.apply(frame("BBBB"))
        state.apply(frame("CCCC"))
        XCTAssertEqual(state.screens["b1"]?.png, "CCCC")
        XCTAssertEqual(state.screens.count, 1)
    }

    func testBotsAreTrackedSeparately() {
        var state = CompanionState()
        state.apply(frame("one", bot: "b1"))
        state.apply(frame("two", bot: "b2"))
        XCTAssertEqual(state.screens["b1"]?.png, "one")
        XCTAssertEqual(state.screens["b2"]?.png, "two")
    }

    func testClosingThePanelForgetsTheFrame() {
        // Otherwise the panel reopens on however the desktop looked last
        // time, which reads as a live view of a stale moment.
        var state = CompanionState()
        state.apply(frame("stale"))
        state.clearScreen("b1")
        XCTAssertNil(state.screens["b1"])
    }

    func testBadBase64DecodesToNilRatherThanCrashing() {
        let good = ScreenFrame(png: "aGVsbG8=", mime: "image/png")
        // The failable initialiser rather than `String(decoding:as:)`: the
        // latter substitutes replacement characters for anything invalid, so
        // a decode that produced garbage would still assert equal to garbage.
        // Here a wrong answer should be nil, and nil fails the test.
        XCTAssertEqual(good.data.flatMap { String(bytes: $0, encoding: .utf8) }, "hello")
        // the view treats nil as "no frame yet", which is the right fallback
        XCTAssertNil(ScreenFrame(png: "not base64 at all!!", mime: "image/png").data)
    }
}
