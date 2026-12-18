import Foundation
import XCTest
@testable import CompanionCore

final class PendingQuestionAnswerTests: XCTestCase {
    func testDraftRemainsAvailableUntilDeliveryIsConfirmed() throws {
        var draft = PendingQuestionAnswer.Draft()
        draft.text = "  Keep my answer 🌱  "
        XCTAssertEqual(draft.begin(), false)
        XCTAssertNil(draft.begin())
        draft.finish(.unconfirmed)
        XCTAssertEqual(draft.text, "  Keep my answer 🌱  ")
        XCTAssertEqual(draft.begin(), true)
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

        var closed = message
        closed.card?.answered = "An earlier answer"
        XCTAssertFalse(original.isPending(in: [closed]))
        var permission = message
        permission.card?.tool = "a tool"
        XCTAssertFalse(original.isPending(in: [permission]))
    }

    func testClosedOrUnconfirmedQuestionDoesNotClearTheText() {
        var draft = PendingQuestionAnswer.Draft()
        draft.text = "Keep this"
        XCTAssertEqual(draft.begin(), false)
        draft.finish(.unconfirmed)
        XCTAssertEqual(draft.begin(), true)
        draft.finish(.closed)
        XCTAssertEqual(draft.text, "Keep this")
        XCTAssertNil(draft.begin())
    }

    func testTransportFailureAndLegacyResponseNeverConfirmOrRepeatAPost() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PendingQuestionHTTPFixture.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let connection = Connection(name: "Question Fixture", host: "question.invalid", port: 8810)
        let client = CompanionClient(connection: connection, token: "fixture-only", session: session)
        let message = makeQuestion()
        let target = try XCTUnwrap(PendingQuestionAnswer(pairingID: connection.id, threadID: "thread", message: message))
        let foreign = try XCTUnwrap(PendingQuestionAnswer(pairingID: "other-pairing", threadID: "thread", message: message))
        let currentPage = try JSONEncoder().encode(ThreadPage(messages: [message], hasMore: false))
        let responses: [PendingQuestionHTTPFixture.Reply] = [
            .failure,
            .success(currentPage),
            .success(Data(#"{"ok":true}"#.utf8)),
            .success(currentPage),
            .success(Data(#"{"ok":true,"outcome":"answered"}"#.utf8)),
        ]
        PendingQuestionHTTPFixture.reset(responses)

        let foreignConfirmed = try await client.answerPendingQuestion(foreign, choice: "private")
        XCTAssertFalse(foreignConfirmed)
        XCTAssertTrue(PendingQuestionHTTPFixture.requests().isEmpty)

        do {
            _ = try await client.answerPendingQuestion(target, choice: "my answer")
            XCTFail("The lost response must surface as a transport failure")
        } catch let error as APIError {
            guard case .transport = error else { return XCTFail("Expected a transport failure") }
        }
        XCTAssertEqual(PendingQuestionHTTPFixture.requests().map(\.httpMethod), ["POST"])

        let pendingBeforeLegacyAnswer = try await client.stillHasPendingQuestion(target)
        XCTAssertTrue(pendingBeforeLegacyAnswer)
        let unconfirmed = try await client.answerPendingQuestion(target, choice: "my answer")
        XCTAssertFalse(unconfirmed)
        let pending = try await client.stillHasPendingQuestion(target)
        XCTAssertTrue(pending)
        let confirmed = try await client.answerPendingQuestion(target, choice: "my answer")
        XCTAssertTrue(confirmed)

        let requests = PendingQuestionHTTPFixture.requests()
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "GET", "POST", "GET", "POST"])
        XCTAssertEqual(requests.map { $0.url?.path }, [
            "/api/threads/thread/respond", "/api/threads/thread/messages", "/api/threads/thread/respond",
            "/api/threads/thread/messages", "/api/threads/thread/respond",
        ])
        let refresh = try XCTUnwrap(requests.dropFirst().first)
        let query = refresh.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }
        XCTAssertEqual(query?.first { $0.name == "around" }?.value, message.id)
        XCTAssertEqual(refresh.cachePolicy, .reloadIgnoringLocalCacheData)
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
        case success(Data)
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
        case let .success(data):
            guard let url = request.url, let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil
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
