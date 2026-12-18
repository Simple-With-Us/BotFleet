import Foundation
import XCTest
@testable import CompanionCore

final class PendingQuestionAnswerTests: XCTestCase {
    func testDraftRemainsAvailableUntilDeliveryIsConfirmed() throws {
        var draft = PendingQuestionAnswer.Draft()
        draft.text = "  Keep my answer 🌱  "
        XCTAssertTrue(draft.begin())
        XCTAssertFalse(draft.begin())
        draft.finish(.unconfirmed)
        XCTAssertEqual(draft.text, "  Keep my answer 🌱  ")
        XCTAssertTrue(draft.begin())
        draft.finish(.delivered)
        XCTAssertEqual(draft.text, "")
        XCTAssertFalse(draft.canSubmit)
    }

    func testDraftAndPendingCheckAreBoundToOneExactQuestion() throws {
        let message = makeQuestion()
        let original = try XCTUnwrap(PendingQuestionAnswer(pairingID: "host", threadID: "thread", message: message))
        var draft = PendingQuestionAnswer.Draft()
        draft.text = "A private answer"
        let drafts = [original: draft]
        for invalidThread in ["", "../thread", "thread/respond", "thread%2Fother", "thread?other", "thread#other"] {
            XCTAssertNil(PendingQuestionAnswer(pairingID: "host", threadID: invalidThread, message: message))
        }

        var replacement = message
        replacement.card?.requestId = "replacement"
        var sibling = message
        sibling.id = "sibling"
        for target in [
            PendingQuestionAnswer(pairingID: "other-host", threadID: "thread", message: message),
            PendingQuestionAnswer(pairingID: "host", threadID: "other-thread", message: message),
            PendingQuestionAnswer(pairingID: "host", threadID: "thread", message: sibling),
            PendingQuestionAnswer(pairingID: "host", threadID: "thread", message: replacement),
        ] {
            XCTAssertNil(drafts[try XCTUnwrap(target)])
        }

        var canonicalAlias = message
        canonicalAlias.id = "cafe\u{301}"
        XCTAssertFalse(original.isPending(in: [canonicalAlias]))
        XCTAssertTrue(original.isPending(in: [message]))
        XCTAssertFalse(original.isPending(in: [message, sibling]))
        XCTAssertFalse(original.isPending(in: [replacement]))
        XCTAssertEqual(original.verification(in: [sibling]), .unverified)
        XCTAssertEqual(original.verification(in: [replacement]), .unverified)

        var closed = message
        closed.card?.answered = "An earlier answer"
        XCTAssertFalse(original.isPending(in: [closed]))
        XCTAssertEqual(original.verification(in: [closed]), .closed)
        closed.card?.requestId = nil
        XCTAssertEqual(original.verification(in: [closed]), .unverified)
        var permission = message
        permission.card?.tool = "a tool"
        XCTAssertFalse(original.isPending(in: [permission]))
    }

    func testClosedOrUnconfirmedQuestionDoesNotClearTheText() {
        var draft = PendingQuestionAnswer.Draft()
        draft.text = "Keep this"
        XCTAssertTrue(draft.begin())
        draft.finish(.unconfirmed)
        XCTAssertTrue(draft.begin())
        draft.finish(.unverified)
        XCTAssertEqual(draft.text, "Keep this")
        XCTAssertTrue(draft.begin())
        draft.finish(.closed)
        XCTAssertEqual(draft.text, "Keep this")
        XCTAssertFalse(draft.begin())
    }

    @MainActor
    func testReusedRequestCannotClaimTheOriginalDraftOrStartAnotherSend() throws {
        let drafts = PendingQuestionDraftStore<Int>()
        let message = makeQuestion()
        var sibling = message
        sibling.id = "sibling"
        let originalQuestion = try XCTUnwrap(PendingQuestionAnswer(pairingID: "host", threadID: "thread", message: message))
        let reusedQuestion = try XCTUnwrap(PendingQuestionAnswer(pairingID: "host", threadID: "thread", message: sibling))
        let original = PendingQuestionDraftStore<Int>.Key(scope: 1, question: originalQuestion)
        let reused = PendingQuestionDraftStore<Int>.Key(scope: 1, question: reusedQuestion)
        let newPairing = PendingQuestionDraftStore<Int>.Key(scope: 2, question: reusedQuestion)
        drafts.setText("  Keep my answer 🌱  ", for: original)
        XCTAssertTrue(drafts.hasConflict(for: reused))
        XCTAssertFalse(drafts.hasConflict(for: newPairing))
        XCTAssertFalse(drafts.begin(for: reused))
        drafts.setText("Do not adopt the old request", for: reused)
        XCTAssertEqual(drafts.draft(for: reused).text, "")
        XCTAssertTrue(drafts.begin(for: original))
        drafts.finish(.unverified, for: original)
        XCTAssertEqual(drafts.draft(for: original).text, "  Keep my answer 🌱  ")
        drafts.forget(pairingID: "host")
        XCTAssertEqual(drafts.draft(for: original).text, "")
    }

    @MainActor
    func testReusedRequestIsAvailableAfterDeliveryButDeliveredCardStaysSuppressed() throws {
        let drafts = PendingQuestionDraftStore<Int>()
        let message = makeQuestion()
        var sibling = message
        sibling.id = "sibling"
        let question = try XCTUnwrap(PendingQuestionAnswer(pairingID: "host", threadID: "thread", message: message))
        let reusedQuestion = try XCTUnwrap(PendingQuestionAnswer(pairingID: "host", threadID: "thread", message: sibling))
        let delivered = PendingQuestionDraftStore<Int>.Key(scope: 1, question: question)
        let reused = PendingQuestionDraftStore<Int>.Key(scope: 1, question: reusedQuestion)

        drafts.setText("Answer", for: delivered)
        XCTAssertTrue(drafts.begin(for: delivered))
        drafts.finish(.delivered, for: delivered)

        XCTAssertEqual(drafts.draft(for: delivered).text, "")
        XCTAssertFalse(drafts.draft(for: delivered).canSubmit)
        XCTAssertFalse(drafts.begin(for: delivered))
        XCTAssertFalse(drafts.hasConflict(for: reused))
        drafts.setText("New card answer", for: reused)
        XCTAssertEqual(drafts.draft(for: reused).text, "New card answer")
    }

    @MainActor
    func testEmptyEditingDraftDoesNotConflictButEmptyInFlightSubmissionDoes() throws {
        let drafts = PendingQuestionDraftStore<Int>()
        let message = makeQuestion()
        var sibling = message
        sibling.id = "sibling"
        let question = try XCTUnwrap(PendingQuestionAnswer(pairingID: "host", threadID: "thread", message: message))
        let reusedQuestion = try XCTUnwrap(PendingQuestionAnswer(pairingID: "host", threadID: "thread", message: sibling))
        let original = PendingQuestionDraftStore<Int>.Key(scope: 1, question: question)
        let reused = PendingQuestionDraftStore<Int>.Key(scope: 1, question: reusedQuestion)

        drafts.setText("Draft to erase", for: original)
        drafts.setText("", for: original)
        XCTAssertFalse(drafts.hasConflict(for: reused))
        drafts.setText("New question", for: reused)
        XCTAssertEqual(drafts.draft(for: reused).text, "New question")
        drafts.setText("", for: reused)

        XCTAssertTrue(drafts.begin(for: original))
        XCTAssertEqual(drafts.draft(for: original).text, "")
        XCTAssertTrue(drafts.hasConflict(for: reused))
        XCTAssertFalse(drafts.begin(for: reused))
        drafts.finish(.unconfirmed, for: original)
    }

    @MainActor
    func testMissingOrReplacedQuestionAndChangedRouteNeverSend() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PendingQuestionHTTPFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let connection = Connection(name: "Question Fixture", host: "question.invalid", port: 8810)
        let client = CompanionClient(connection: connection, token: "fixture-only", session: session)
        let message = makeQuestion()
        let target = try XCTUnwrap(PendingQuestionAnswer(pairingID: connection.id, threadID: "thread", message: message))
        func page(_ messages: [Message]) throws -> Data {
            try JSONEncoder().encode(ThreadPage(messages: messages, hasMore: false))
        }
        var sibling = message
        sibling.id = "sibling"
        var closed = message
        closed.card?.dismissed = true
        PendingQuestionHTTPFixture.reset([
            .http(Data(), 404), .http(try page([])), .http(try page([sibling])),
            .http(try page([message, sibling])), .http(try page([closed])), .http(try page([message])),
        ])
        let expectedOutcomes: [PendingQuestionAnswer.Draft.Phase] = [
            .unverified, .unverified, .unverified, .unverified, .closed,
        ]
        for expected in expectedOutcomes {
            let result = try await client.answerPendingQuestion(target, choice: "my answer", isCurrent: { true })
            XCTAssertEqual(result, expected)
        }
        var routeChecks = 0
        let staleResult = try await client.answerPendingQuestion(target, choice: "my answer") {
            routeChecks += 1
            return routeChecks == 1
        }
        XCTAssertEqual(staleResult, .unverified)
        XCTAssertEqual(routeChecks, 2)
        XCTAssertEqual(PendingQuestionHTTPFixture.requests().map(\.httpMethod), Array(repeating: "GET", count: 6))
    }

    @MainActor
    func testTransportFailureAndLegacyResponseNeverConfirmOrRepeatAPost() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PendingQuestionHTTPFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let connection = Connection(name: "Question Fixture", host: "question.invalid", port: 8810)
        let client = CompanionClient(connection: connection, token: "fixture-only", session: session)
        var message = makeQuestion()
        message.id = "caf\u{e9}+a&b"
        let target = try XCTUnwrap(PendingQuestionAnswer(pairingID: connection.id, threadID: "thread", message: message))
        let foreign = try XCTUnwrap(PendingQuestionAnswer(pairingID: "other-pairing", threadID: "thread", message: message))
        let currentPage = try JSONEncoder().encode(ThreadPage(messages: [message], hasMore: false))
        let responses: [PendingQuestionHTTPFixture.Reply] = [
            .http(currentPage), .failure,
            .http(currentPage), .http(Data(#"{"ok":true}"#.utf8)),
            .http(currentPage), .http(Data(#"{"ok":true,"outcome":"unavailable"}"#.utf8)),
            .http(currentPage), .http(Data(#"{"ok":true,"outcome":"answered"}"#.utf8)),
        ]
        PendingQuestionHTTPFixture.reset(responses)

        let foreignConfirmed = try await client.answerPendingQuestion(foreign, choice: "private", isCurrent: { true })
        XCTAssertEqual(foreignConfirmed, .unverified)
        XCTAssertTrue(PendingQuestionHTTPFixture.requests().isEmpty)

        do {
            _ = try await client.answerPendingQuestion(target, choice: "my answer", isCurrent: { true })
            XCTFail("The lost response must surface as a transport failure")
        } catch let error as APIError {
            guard case .transport = error else { return XCTFail("Expected a transport failure") }
        }
        XCTAssertEqual(PendingQuestionHTTPFixture.requests().map(\.httpMethod), ["GET", "POST"])

        let unconfirmed = try await client.answerPendingQuestion(target, choice: "my answer", isCurrent: { true })
        XCTAssertEqual(unconfirmed, .unconfirmed)
        XCTAssertEqual(PendingQuestionHTTPFixture.requests().map(\.httpMethod), ["GET", "POST", "GET", "POST"])
        let unavailable = try await client.answerPendingQuestion(target, choice: "my answer", isCurrent: { true })
        XCTAssertEqual(unavailable, .unconfirmed)
        let confirmed = try await client.answerPendingQuestion(target, choice: "my answer", isCurrent: { true })
        XCTAssertEqual(confirmed, .delivered)

        let requests = PendingQuestionHTTPFixture.requests()
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "POST", "GET", "POST", "GET", "POST", "GET", "POST"])
        XCTAssertEqual(requests.map { $0.url?.path }, Array(repeating: [
            "/api/threads/thread/messages", "/api/threads/thread/respond",
        ], count: 4).flatMap { $0 })
        let refresh = try XCTUnwrap(requests.first)
        let query = refresh.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }
        XCTAssertEqual(query?.first { $0.name == "around" }?.value, message.id)
        XCTAssertEqual(query?.first { $0.name == "limit" }?.value, "1")
        XCTAssertEqual(refresh.cachePolicy, .reloadIgnoringLocalCacheData)
        for write in requests where write.httpMethod == "POST" {
            let url = try XCTUnwrap(write.url)
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.queryItems, [URLQueryItem(name: "expectedQuestionId", value: message.id)])
            XCTAssertTrue(components.percentEncodedQuery?.contains("%2B") == true)
            XCTAssertFalse(url.absoluteString.contains("my%20answer"))
        }
    }

    private func makeQuestion() -> Message {
        var message = Message(id: "caf\u{e9}", role: .bot, kind: .options, at: 1)
        message.card = OptionCard(
            title: "Which label?", subtitle: "", options: [], answered: nil, dismissed: nil,
            requestId: "ask", tool: nil, held: nil, allowKey: nil
        )
        return message
    }
}

private final class PendingQuestionHTTPFixture: URLProtocol {
    enum Reply {
        case http(Data, Int = 200)
        case failure
    }

    private static let lock = NSLock()
    private nonisolated(unsafe) static var replies: [Reply] = []
    private nonisolated(unsafe) static var captured: [URLRequest] = []

    static func reset(_ replies: [Reply]) {
        lock.withLock {
            self.replies = replies
            captured = []
        }
    }

    static func requests() -> [URLRequest] { lock.withLock { captured } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let reply = Self.lock.withLock {
            Self.captured.append(request)
            return Self.replies.isEmpty ? Reply.failure : Self.replies.removeFirst()
        }
        switch reply {
        case let .http(data, status):
            guard let url = request.url, let response = HTTPURLResponse(
                url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil
            ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case .failure:
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        }
    }

    override func stopLoading() {}
}
