import Foundation
import XCTest
@testable import CompanionCore

final class HostedMessageReplyTests: XCTestCase {
    private let receiptID = "9a7ce8c4-6220-4731-9c2a-138a9cf68344"
    private let replyText = "Continue from here"

    func testReplyCapturesSelectedMessageAndCurrentLeaf() throws {
        let (bot, state, source, leaf) = try fixture()

        let reply = try XCTUnwrap(HostedMessageReply(bot: bot, message: source, state: state))

        XCTAssertEqual(reply.botID, bot.id)
        XCTAssertEqual(reply.threadID, bot.threadId)
        XCTAssertEqual(reply.sourceID, source.id)
        XCTAssertEqual(reply.leafID, leaf.id)
        XCTAssertTrue(reply.isCurrent(bot: bot, state: state))
    }

    func testBusySelectionCanRetryOnlyWhileTheOriginalBranchSurvives() throws {
        let (original, initialState, source, _) = try fixture()
        var bot = original
        var state = initialState
        let reply = try XCTUnwrap(HostedMessageReply(bot: bot, message: source, state: state))
        bot.busy = true
        state.bots = [bot]
        XCTAssertThrowsError(try reply.requireSendable(bot: bot, state: state, canWrite: false)) { error in
            guard case APIError.status(429, _) = error else { return XCTFail("Expected a busy response") }
        }
        bot.busy = false
        state.bots = [bot]
        XCTAssertNoThrow(try reply.requireSendable(bot: bot, state: state, canWrite: true))
        XCTAssertThrowsError(try reply.requireSendable(bot: bot, state: state, canWrite: false))
        bot.activeLeafId = source.id
        state.bots = [bot]
        XCTAssertThrowsError(try reply.requireSendable(bot: bot, state: state, canWrite: true)) { error in
            guard case APIError.status(409, _) = error else { return XCTFail("Expected a stale branch") }
        }
        for code in [408, 425, 429, 503] { XCTAssertFalse(HostedMessageReply.needsNewSelection(after: code)) }
        for code in [400, 401, 403, 404, 409] { XCTAssertTrue(HostedMessageReply.needsNewSelection(after: code)) }
    }

    func testReplyBecomesStaleWhenTheActiveLeafChanges() throws {
        let (bot, state, source, _) = try fixture()
        let reply = try XCTUnwrap(HostedMessageReply(bot: bot, message: source, state: state))
        var changed = state
        var changedBot = bot
        changedBot.activeLeafId = "other-leaf"
        changed.bots = [changedBot]

        XCTAssertFalse(reply.isCurrent(bot: changedBot, state: changed))
    }

    func testPersistedReplyConfirmsDeliveryAfterTheBotMovesToANewerLeaf() throws {
        let (originalBot, originalState, source, leaf) = try fixture()
        var bot = originalBot
        var state = originalState
        let reply = try XCTUnwrap(HostedMessageReply(bot: bot, message: source, state: state))
        let accepted = receipt(for: reply, text: replyText)
        var next = Message(id: "new-leaf", role: .bot, kind: .text, at: 4)
        next.text = "Continuing"
        next.parentId = accepted.id
        bot.activeLeafId = next.id
        bot.busy = true
        state.bots = [bot]
        state.messages[bot.threadId] = [source, leaf, accepted, next]

        XCTAssertFalse(reply.isCurrent(bot: bot, state: state))
        XCTAssertTrue(reply.wasAccepted(bot: bot, state: state, requestID: receiptID, text: replyText))
        state.messages[bot.threadId] = [source, leaf, next]
        XCTAssertFalse(reply.wasAccepted(bot: bot, state: state, requestID: receiptID, text: replyText))
    }

    func testReceiptRequiresExactTextNonceQuotedMessageAndParent() throws {
        let (bot, state, source, leaf) = try fixture()
        let reply = try XCTUnwrap(HostedMessageReply(bot: bot, message: source, state: state))
        let text = "Caf\u{E9}"
        let accepted = receipt(for: reply, text: text)
        var changed = state
        changed.messages[bot.threadId] = [source, leaf, accepted]

        XCTAssertFalse(reply.wasAccepted(bot: bot, state: changed, requestID: receiptID, text: "Cafe\u{301}"))
        XCTAssertFalse(reply.wasAccepted(bot: bot, state: changed, requestID: receiptID.uppercased(), text: text))

        var wrongSource = accepted
        wrongSource.replyToId = leaf.id
        changed.messages[bot.threadId] = [source, leaf, wrongSource]
        XCTAssertFalse(reply.wasAccepted(bot: bot, state: changed, requestID: receiptID, text: text))

        var wrongParent = accepted
        wrongParent.parentId = source.id
        changed.messages[bot.threadId] = [source, leaf, wrongParent]
        XCTAssertFalse(reply.wasAccepted(bot: bot, state: changed, requestID: receiptID, text: text))

        var editedSource = source
        editedSource.text = "Changed after the reply was selected"
        changed.messages[bot.threadId] = [editedSource, leaf, accepted]
        XCTAssertFalse(reply.wasAccepted(bot: bot, state: changed, requestID: receiptID, text: text))
    }

    func testReceiptRequiresTheOriginalBotThreadAndHostState() throws {
        let (bot, originalState, source, leaf) = try fixture()
        let reply = try XCTUnwrap(HostedMessageReply(bot: bot, message: source, state: originalState))
        let accepted = receipt(for: reply, text: replyText)
        let (otherBot, _, _, _) = try fixture(botID: "bot-two", threadID: "thread-two")
        var originalHost = originalState
        originalHost.bots.append(otherBot)
        originalHost.messages[otherBot.threadId] = [source, leaf, accepted]
        XCTAssertFalse(reply.wasAccepted(bot: bot, state: originalHost, requestID: receiptID, text: replyText))

        originalHost.messages[bot.threadId] = [source, leaf, accepted]
        XCTAssertFalse(reply.wasAccepted(bot: otherBot, state: originalHost, requestID: receiptID, text: replyText))

        var cache = CompanionHostStateCache()
        var otherHost = cache.activate(pairingID: "server", parking: originalHost, for: "mac")
        otherHost.bots = originalState.bots
        otherHost.messages = originalState.messages
        XCTAssertFalse(reply.wasAccepted(bot: bot, state: otherHost, requestID: receiptID, text: replyText))

        let restored = cache.activate(pairingID: "mac", parking: otherHost, for: "server")
        XCTAssertTrue(reply.wasAccepted(bot: bot, state: restored, requestID: receiptID, text: replyText))
    }

    func testDuplicateNonceAndQueueRowsDoNotConfirmDelivery() throws {
        let (bot, originalState, source, leaf) = try fixture()
        let reply = try XCTUnwrap(HostedMessageReply(bot: bot, message: source, state: originalState))
        let accepted = receipt(for: reply, text: replyText)
        var state = originalState
        var duplicate = Message(id: "different-message", role: .user, kind: .text, at: 4)
        duplicate.clientNonce = receiptID
        state.messages[bot.threadId] = [source, leaf, accepted, duplicate]
        XCTAssertFalse(reply.wasAccepted(bot: bot, state: state, requestID: receiptID, text: replyText))

        var queued = accepted
        queued.queued = true
        state.messages[bot.threadId] = [source, leaf, queued]
        XCTAssertFalse(reply.wasAccepted(bot: bot, state: state, requestID: receiptID, text: replyText))

        state.messages[bot.threadId] = [source, leaf]
        state.rememberPendingSend(threadId: bot.threadId, id: accepted.id, text: replyText, queued: false,
                                  clientNonce: receiptID)
        XCTAssertFalse(reply.wasAccepted(bot: bot, state: state, requestID: receiptID, text: replyText))
    }

    func testDuplicateMessageIDsOnTheActiveBranchAreAmbiguous() throws {
        let (bot, state, source, leaf) = try fixture()
        var ambiguous = state
        var duplicate = source
        duplicate.text = "Different content with the same ID"
        ambiguous.messages[bot.threadId] = [source, duplicate, leaf]

        XCTAssertNil(HostedMessageReply(bot: bot, message: source, state: ambiguous))
    }

    func testBothReplyCapabilitiesAreRequired() throws {
        let (bot, state, source, _) = try fixture()
        var unsupportedBot = bot
        unsupportedBot.supportsScopedReplies = false
        XCTAssertNil(HostedMessageReply(bot: unsupportedBot, message: source, state: state))

        var chronological = state
        chronological.hydrate(Fleet(bots: [bot], groups: [], usesChronologicalTranscript: true))
        XCTAssertNil(HostedMessageReply(bot: bot, message: source, state: chronological))
    }

    func testAChangedSourceMessageInvalidatesTheCapturedReply() throws {
        let (bot, state, source, leaf) = try fixture()
        let reply = try XCTUnwrap(HostedMessageReply(bot: bot, message: source, state: state))
        var changed = state
        var edited = source
        edited.text = "Edited after selection"
        changed.messages[bot.threadId] = [edited, leaf]

        XCTAssertFalse(reply.isCurrent(bot: bot, state: changed))
    }

    func testSameMessageIDInAnotherBotsThreadDoesNotChangeTheReplyOwner() throws {
        let (bot, state, source, _) = try fixture()
        let reply = try XCTUnwrap(HostedMessageReply(bot: bot, message: source, state: state))
        let (otherBot, _, otherSource, otherLeaf) = try fixture(botID: "bot-two", threadID: "thread-two")
        var withOtherBot = state
        withOtherBot.bots.append(otherBot)
        withOtherBot.messages[otherBot.threadId] = [otherSource, otherLeaf]

        XCTAssertTrue(reply.isCurrent(bot: bot, state: withOtherBot))
        XCTAssertFalse(reply.isCurrent(bot: otherBot, state: withOtherBot))
    }

    func testOnlyUnqueuedTextMessagesWithoutStructuredPayloadCanBeSelected() throws {
        let (bot, state, source, _) = try fixture()

        var queued = source
        queued.queued = true
        assertRejected(queued, bot: bot, state: state)

        var system = source
        system.role = .system
        assertRejected(system, bot: bot, state: state)

        var nonText = source
        nonText.kind = .activity
        assertRejected(nonText, bot: bot, state: state)

        var empty = source
        empty.text = " \n"
        assertRejected(empty, bot: bot, state: state)

        var command = source
        command.command = MessageCommand(id: "command-one", name: "compact", source: "fixture", role: "user")
        assertRejected(command, bot: bot, state: state)

        var card = source
        card.card = OptionCard(title: "Choose", subtitle: "Pick one", options: [])
        assertRejected(card, bot: bot, state: state)

        var recording = source
        recording.recording = IncomingRecording(path: "/fixture/audio.wav", transcript: "spoken words")
        assertRejected(recording, bot: bot, state: state)

        var attachment = source
        attachment.text = "Review <attached-file path=\"/fixture/private.pdf\" />"
        assertRejected(attachment, bot: bot, state: state)
    }

    func testPreviewIsBoundedAndRedactsSensitiveText() throws {
        let (bot, state, _, _) = try fixture(text: "Bearer sk-test-secret123 " + String(repeating: "long ", count: 300))
        let source = try XCTUnwrap(state.messages[bot.threadId]?.first)
        let reply = try XCTUnwrap(HostedMessageReply(bot: bot, message: source, state: state))

        XCTAssertLessThanOrEqual(reply.preview.count, 240)
        XCTAssertFalse(reply.preview.contains("sk-test-secret123"))
    }

    func testFormattingCannotHideAnAssignmentFromTheExcerpt() throws {
        let value = String(repeating: "123", count: 10)
        let (bot, state, source, _) = try fixture(text: "**API_TOKEN**=" + value)
        let reply = try XCTUnwrap(HostedMessageReply(bot: bot, message: source, state: state))
        XCTAssertFalse(reply.preview.contains(value))
        XCTAssertTrue(reply.preview.contains("redacted"))
    }

    func testSendReplyUsesScopedIdempotentWireBody() async throws {
        let (bot, state, source, _) = try fixture()
        let reply = try XCTUnwrap(HostedMessageReply(bot: bot, message: source, state: state))
        let (client, session) = buildClient()
        defer { session.invalidateAndCancel() }
        ReplyRequest.reset()
        let requestID = "9a7ce8c4-6220-4731-9c2a-138a9cf68344"

        let result = try await client.sendReply(text: "Continue from here", to: reply, requestID: requestID)

        XCTAssertEqual(result.ok, true)
        let capture = try XCTUnwrap(ReplyRequest.captured().first)
        XCTAssertEqual(capture.method, "POST")
        XCTAssertEqual(capture.path, "/api/bots/bot-one/messages")
        XCTAssertEqual(capture.authorization, "Bearer fixture-only")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: capture.body) as? [String: String])
        XCTAssertEqual(body, [
            "text": "Continue from here", "threadId": "thread-one", "idempotencyKey": requestID,
            "replyToId": "source-one", "expectedReplyLeafId": "leaf-one",
        ])
        XCTAssertEqual(Set(body.keys), ["text", "threadId", "idempotencyKey", "replyToId", "expectedReplyLeafId"])
        XCTAssertEqual(ReplyRequest.captured().count, 1)
    }

    private func fixture(
        botID: String = "bot-one", threadID: String = "thread-one", text: String = "Question from the user"
    ) throws -> (Bot, CompanionState, Message, Message) {
        let botData = Data("""
        {"id":"\(botID)","threadId":"\(threadID)","name":"Fixture","title":"Assistant",
         "description":"","notifications":false,"color":"#3366ff","unread":false,"createdAt":1,
         "modelSelection":{"instanceId":"fixture","model":"fixture"},"supportsScopedReplies":true,
         "activeLeafId":"leaf-one"}
        """.utf8)
        var bot = try JSONDecoder().decode(Bot.self, from: botData)
        bot.activeLeafId = "leaf-one"
        var source = Message(id: "source-one", role: .user, kind: .text, at: 1)
        source.text = text
        var leaf = Message(id: "leaf-one", role: .bot, kind: .text, at: 2)
        leaf.text = "Answer"
        leaf.parentId = source.id
        bot.messages = [source, leaf]
        var state = CompanionState()
        state.bots = [bot]
        state.messages[threadID] = [source, leaf]
        return (bot, state, source, leaf)
    }

    private func receipt(for reply: HostedMessageReply, text: String) -> Message {
        var message = Message(id: "accepted-message", role: .user, kind: .text, at: 3)
        message.clientNonce = receiptID
        message.parentId = reply.leafID
        message.replyToId = reply.sourceID
        message.text = text
        return message
    }

    private func buildClient() -> (CompanionClient, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ReplyRequest.self]
        let session = URLSession(configuration: configuration)
        let client = CompanionClient(
            connection: Connection(name: "Fixture", host: "127.0.0.1", port: 8810),
            token: "fixture-only", session: session
        )
        return (client, session)
    }

    private func assertRejected(_ message: Message, bot: Bot, state: CompanionState,
                                file: StaticString = #filePath, line: UInt = #line) {
        var currentBot = bot
        currentBot.messages = [message, state.messages[bot.threadId]?.last].compactMap { $0 }
        var currentState = state
        currentState.messages[bot.threadId] = currentBot.messages
        XCTAssertNil(HostedMessageReply(bot: currentBot, message: message, state: currentState), file: file, line: line)
    }
}

private final class ReplyRequest: URLProtocol {
    struct Capture {
        let method: String?
        let path: String
        let authorization: String?
        let body: Data
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var captures: [Capture] = []

    static func reset() { lock.withLock { captures = [] } }
    static func captured() -> [Capture] { lock.withLock { captures } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }

    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.withLock {
            Self.captures.append(Capture(
                method: request.httpMethod,
                path: url.path,
                authorization: request.value(forHTTPHeaderField: "Authorization"),
                body: Self.readBody(from: request) ?? Data()
            ))
        }
        let response = HTTPURLResponse(
            url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"ok":true}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
