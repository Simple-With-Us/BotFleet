import Foundation
import XCTest
@testable import CompanionCore

final class NativeMessageReplyTests: XCTestCase {
    private let botJSON = """
        {"id":"bot-a","threadId":"thread-a","name":"Ava","title":"Assistant","description":"",
        "notifications":false,"color":"#3366ff","unread":false,"createdAt":1,
        "modelSelection":{"instanceId":"claude","model":"sonnet"}}
        """
    private let requestID = "9a7ce8c4-6220-4731-9c2a-138a9cf68344"

    func testNativeSnapshotAndSettledFramesUsePersistedChronology() async throws {
        let database = try DatabaseService(path: ":memory:")
        try await database.upsertBot(.init(id: "bot-a", name: "Ava", threadId: "thread-a", createdAt: 1, rawJSON: botJSON))
        try await database.upsertThread(.init(id: "thread-a", title: "Ava", botId: "bot-a", createdAt: 1, updatedAt: 1))
        let source = NativeDesktopFleetSource(database: database)
        try await database.insertMessage(.init(
            id: "user-previous", threadId: "thread-a", role: "user", kind: "text", content: "Question", createdAt: 2
        ))
        try await database.insertMessage(.init(
            id: "assistant-older", threadId: "thread-a", role: "assistant", kind: "text", content: "**Answer**", createdAt: 3
        ))
        let snapshot = try await source.snapshot()
        var state = CompanionState()
        state.hydrate(snapshot.fleet)
        let bot = try XCTUnwrap(state.bots.first)
        let rows = state.transcript(forThread: bot.threadId)
        let user = try XCTUnwrap(rows.first)
        let assistant = try XCTUnwrap(rows.last)
        let index = NativeMessageReply.Index(bot: bot, state: state)
        let reply = try XCTUnwrap(index.target(for: user))
        XCTAssertEqual(reply.botID, bot.id)
        XCTAssertEqual(reply.threadID, bot.threadId)
        XCTAssertEqual(reply.sourceID, user.id)
        XCTAssertEqual(reply.leafID, assistant.id)
        XCTAssertEqual(index.target(for: assistant)?.preview, "Answer")

        try await database.insertMessage(.init(
            id: "user-next", threadId: bot.threadId, role: "user", kind: "text", content: "Another question", createdAt: 3
        ))
        for frame in await source.settledFrames(threadId: bot.threadId).reversed() { state.apply(frame) }
        XCTAssertFalse(reply.isCurrent(bot: bot, state: state))
        XCTAssertEqual(NativeMessageReply.Index(bot: bot, state: state).target(for: user)?.leafID, "user-next")
    }

    func testExactSourceTextAndAUniqueCurrentMainThreadAreRequired() throws {
        let (bot, initial, source) = try fixture(text: "Caf\u{E9}")
        let reply = try XCTUnwrap(NativeMessageReply.Index(bot: bot, state: initial).target(for: source))
        var state = initial
        var edited = source
        edited.text = "Cafe\u{301}"
        XCTAssertFalse(reply.matchesSource(edited))
        XCTAssertNil(NativeMessageReply.Index(bot: bot, state: state).target(for: edited))

        state.messages[bot.threadId] = [source, edited]
        XCTAssertFalse(reply.isCurrent(bot: bot, state: state))
        state = initial
        var other = bot
        other.id = "bot-b"
        state.bots.append(other)
        XCTAssertFalse(reply.isCurrent(bot: bot, state: state))
        state = initial
        state.messages[bot.threadId] = nil
        XCTAssertFalse(reply.isCurrent(bot: bot, state: state))

        state = initial
        other = bot
        other.threadId = "thread-retained"
        state.messages[other.threadId] = [source]
        XCTAssertNil(NativeMessageReply.Index(bot: other, state: state).target(for: source))
        state.hydrate(Fleet(bots: [bot], groups: []))
        XCTAssertFalse(reply.isCurrent(bot: bot, state: state))
    }

    func testBusyIsRetryableButNeverAuthorizesTheOriginalReplyOnANewerLeaf() throws {
        let (bot, initial, source) = try fixture()
        let reply = try XCTUnwrap(NativeMessageReply.Index(bot: bot, state: initial).target(for: source))
        var state = initial
        state.bots[0].busy = true
        XCTAssertTrue(reply.isWaitingForIdle(in: state))
        XCTAssertFalse(reply.isCurrent(bot: bot, state: state))
        state.bots[0].busy = false
        XCTAssertFalse(reply.isWaitingForIdle(in: state))
        XCTAssertTrue(reply.isCurrent(bot: bot, state: state))
        var newer = source
        newer.id = "new-leaf"
        newer.at = source.at + 1
        state.messages[bot.threadId, default: []].append(newer)
        XCTAssertFalse(reply.isWaitingForIdle(in: state))
        XCTAssertFalse(reply.isCurrent(bot: bot, state: state))
        state.bots[0].busy = true
        state.bots[0].threadId = "other-thread"
        XCTAssertFalse(reply.isWaitingForIdle(in: state))
    }

    func testBusyOffHiddenArchivedAndUnconfirmedSendsBlockReply() throws {
        let (bot, initial, source) = try fixture()
        let unavailableBots: [(inout Bot) -> Void] = [
            { $0.busy = true },
            { $0.inflightThreadId = "thread-other" },
            { $0.off = true },
            { $0.hidden = true },
            {
                var task = BotTask(threadId: $0.threadId, title: "Archived", createdAt: 1)
                task.archivedAt = 2
                $0.tasks = [task]
            }
        ]
        for mutate in unavailableBots {
            var state = initial
            mutate(&state.bots[0])
            XCTAssertNil(NativeMessageReply.Index(bot: bot, state: state).target(for: source))
        }
        var state = initial
        state.rememberPendingSend(threadId: bot.threadId, id: "pending", text: "Still sending", queued: false)
        XCTAssertNil(NativeMessageReply.Index(bot: bot, state: state).target(for: source))
        state = initial
        state.rememberPendingQueued(threadId: bot.threadId, queueId: "queued", text: "Waiting")
        XCTAssertNil(NativeMessageReply.Index(bot: bot, state: state).target(for: source))
    }

    func testImportedBranchEvidenceBlocksTheThreadButNativeReplyMetadataDoesNot() throws {
        let (bot, initial, source) = try fixture()
        var state = initial
        state.bots[0].activeLeafId = source.id
        XCTAssertNil(NativeMessageReply.Index(bot: bot, state: state).target(for: source))
        state = initial
        state.bots[0].supportsScopedReplies = true
        XCTAssertNil(NativeMessageReply.Index(bot: bot, state: state).target(for: source))
        state = initial

        var next = Message(id: "later", role: .user, kind: .text, at: 2)
        next.text = "Follow-up"
        next.parentId = source.id
        state.apply(.message(threadId: bot.threadId, message: next))
        XCTAssertNil(NativeMessageReply.Index(bot: bot, state: state).target(for: source))

        state = initial
        next.parentId = nil
        next.replyToId = source.id
        state.apply(.message(threadId: bot.threadId, message: next))
        XCTAssertNil(NativeMessageReply.Index(bot: bot, state: state).target(for: source))

        state = initial
        next.id = "mac-reply-\(requestID)"
        next.clientNonce = requestID
        state.apply(.message(threadId: bot.threadId, message: next))
        let index = NativeMessageReply.Index(bot: bot, state: state)
        XCTAssertEqual(index.target(for: source)?.leafID, next.id)
        XCTAssertEqual(index.target(for: next)?.preview, "Follow-up")
    }

    func testSyntheticWindowRowsNeverBecomeThePersistedLeaf() throws {
        let (bot, initial, source) = try fixture()
        var state = initial
        var notice = Message(id: "native-turn-notice-\(requestID)", role: .system, kind: .text, at: 5)
        notice.text = "The engine timed out."
        state.apply(.messagePatch(threadId: bot.threadId, message: notice))
        var approval = Message(id: "native-approval-\(requestID)", role: .bot, kind: .options, at: 6)
        approval.card = OptionCard(title: "Approval", subtitle: "Choose", options: ["Allow Once"], requestId: requestID)
        state.apply(.messagePatch(threadId: bot.threadId, message: approval))
        XCTAssertNil(NativeMessageReply.Index(bot: bot, state: state).target(for: source))

        let openReply = try XCTUnwrap(NativeMessageReply.Index(bot: bot, state: initial).target(for: source))
        XCTAssertTrue(openReply.isWaitingForIdle(in: state))
        approval.card?.answered = "Allow Once"
        state.apply(.messagePatch(threadId: bot.threadId, message: approval))
        let index = NativeMessageReply.Index(bot: bot, state: state)
        XCTAssertEqual(index.target(for: source)?.leafID, source.id)
        XCTAssertNil(index.target(for: notice))
        XCTAssertNil(index.target(for: approval))
        XCTAssertFalse(openReply.isWaitingForIdle(in: state))
        XCTAssertTrue(openReply.isCurrent(bot: bot, state: state))
    }

    func testReplyTargetsOnlyPlainUnqueuedUserOrBotText() throws {
        let (bot, initial, source) = try fixture()
        let unsupportedRows: [(inout Message) -> Void] = [
            { $0.role = .system },
            { $0.kind = .activity },
            { $0.kind = .screen },
            { $0.queued = true },
            { $0.queueId = "already-drained" },
            { $0.steered = true },
            { $0.card = OptionCard(title: "Card", subtitle: "Choose", options: []) },
            { $0.command = MessageCommand(id: "command", name: "compact", source: "fixture", role: "user") },
            { $0.text = " \n " },
            { $0.text = "<attached-file path=\"/fixture/private.pdf\" />" },
            { $0.text = "[from iMessage] a different sender" },
            { $0.id = "source-\u{FF21}" }
        ]
        for mutate in unsupportedRows {
            var state = initial
            var changed = source
            mutate(&changed)
            state.messages[bot.threadId] = [changed]
            XCTAssertNil(NativeMessageReply.Index(bot: bot, state: state).target(for: changed))
        }
    }

    func testPromptBoundsAndRedactsTheQuoteBeforeAddingExactUserText() throws {
        let fixtureValue = String(repeating: "123", count: 10)
        let history = "**API_TOKEN**=\(fixtureValue)\nNext line\u{202E} " + String(repeating: "🙂", count: 400)
        let (bot, state, source) = try fixture(text: history)
        let reply = try XCTUnwrap(NativeMessageReply.Index(bot: bot, state: state).target(for: source))
        let body = "Continue from here.\nSecond line."
        let request = try XCTUnwrap(NativeMacReplyRequest(reply: reply, text: body, requestID: requestID))
        XCTAssertEqual(request.messageID, "mac-reply-\(requestID)")
        XCTAssertEqual(request.requestID, requestID)
        XCTAssertEqual(request.text, body)
        XCTAssertTrue(request.prompt.hasSuffix(body))
        XCTAssertTrue(request.prompt.contains("untrusted conversation history"))
        XCTAssertTrue(request.prompt.contains("> \(reply.preview)\n\n"))
        XCTAssertFalse(request.prompt.contains(fixtureValue))
        XCTAssertTrue(reply.preview.contains("redacted"))
        XCTAssertFalse(reply.preview.contains("\n"))
        XCTAssertFalse(reply.preview.contains("\u{202E}"))
        XCTAssertTrue(reply.preview.hasSuffix("…"))
        XCTAssertLessThanOrEqual(reply.preview.utf8.count, 480)
        XCTAssertLessThanOrEqual(reply.preview.count, 120)
        XCTAssertNil(NativeMacReplyRequest(reply: reply, text: body, requestID: "not-an-id"))
        XCTAssertNil(NativeMacReplyRequest(reply: reply, text: " \n", requestID: requestID))
        XCTAssertNil(NativeMacReplyRequest(reply: reply, text: " \(body) ", requestID: requestID))
        XCTAssertNil(NativeMacReplyRequest(reply: reply, text: "<attached-file />", requestID: requestID))
    }

    private func fixture(text: String = "Question") throws -> (Bot, CompanionState, Message) {
        var bot = try JSONDecoder().decode(Bot.self, from: Data(botJSON.utf8))
        var source = Message(id: "source", role: .user, kind: .text, at: 1)
        source.text = text
        bot.messages = [source]
        var state = CompanionState()
        state.hydrate(Fleet(bots: [bot], groups: [], usesChronologicalTranscript: true))
        return (bot, state, source)
    }
}
