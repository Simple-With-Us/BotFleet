#if os(macOS)
import Foundation
import XCTest
@testable import CompanionCore

// MARK: - Rules

final class SideQuestionTests: XCTestCase {
    func testTheAnswerCarriesItsSideIdAndText() throws {
        let answer = try JSONDecoder().decode(
            SideQuestionAnswer.self,
            from: Data(#"{"sideId":"side-1","text":"It is the router."}"#.utf8)
        )
        XCTAssertEqual(answer.sideId, "side-1")
        XCTAssertEqual(answer.text, "It is the router.")
    }

    func testATurnCarriesItsRole() throws {
        let person = try JSONDecoder().decode(SideTurn.self, from: Data(#"{"role":"user","text":"What is this?"}"#.utf8))
        XCTAssertEqual(person.role, .user)
        XCTAssertEqual(person.text, "What is this?")

        let bot = try JSONDecoder().decode(SideTurn.self, from: Data(#"{"role":"bot","text":"The router."}"#.utf8))
        XCTAssertEqual(bot.role, .bot)
        XCTAssertEqual(bot.text, "The router.")
    }

    func testTheCeilingsAreTheHarnessOnes() {
        XCTAssertEqual(SideQuestion.maxCharacters, 4_000)
        XCTAssertEqual(SideQuestion.maxExchanges, 20)
    }

    func testASideIdIsLettersDigitsDashAndUnderscore() {
        XCTAssertTrue(SideQuestion.isValidSideId("side-1"))
        XCTAssertTrue(SideQuestion.isValidSideId("A_b-9"))
        XCTAssertTrue(SideQuestion.isValidSideId(String(repeating: "a", count: 100)))

        XCTAssertFalse(SideQuestion.isValidSideId(""))
        XCTAssertFalse(SideQuestion.isValidSideId("side 1"))
        XCTAssertFalse(SideQuestion.isValidSideId("side/1"))
        XCTAssertFalse(SideQuestion.isValidSideId("café"))
        XCTAssertFalse(SideQuestion.isValidSideId(String(repeating: "a", count: 101)))
    }

    func testTheCommandIsReadFromTheLine() {
        XCTAssertEqual(SideQuestionCommand.question(in: "/btw What is this?"), "What is this?")
        XCTAssertEqual(SideQuestionCommand.question(in: "  /BTW   What is this?  "), "What is this?")
        XCTAssertEqual(SideQuestionCommand.question(in: "/Btw What is this?"), "What is this?")

        // Ordinary text, and a line that only looks like the command.
        XCTAssertNil(SideQuestionCommand.question(in: "What is this?"))
        XCTAssertNil(SideQuestionCommand.question(in: "btw What is this?"))
        XCTAssertNil(SideQuestionCommand.question(in: "/btwx What is this?"))
        XCTAssertNil(SideQuestionCommand.question(in: "/btw"))
        XCTAssertNil(SideQuestionCommand.question(in: "/btw "))
    }
}

// MARK: - Client

private final class SideQuestionStub: URLProtocol {
    struct Capture {
        let method: String?
        let path: String
        let body: Data?
    }

    static let lock = NSLock()
    static var captures: [Capture] = []
    static var statusCode = 200
    static var responseBody = Data(#"{"sideId":"side-1","text":"It is the router."}"#.utf8)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.captures.append(Capture(
            method: request.httpMethod,
            path: request.url?.path ?? "",
            body: Self.readBody(from: request)
        ))
        let statusCode = Self.statusCode
        let responseBody = Self.responseBody
        Self.lock.unlock()

        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: responseBody)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func reset(
        statusCode: Int = 200,
        responseBody: Data = Data(#"{"sideId":"side-1","text":"It is the router."}"#.utf8)
    ) {
        lock.lock()
        captures = []
        self.statusCode = statusCode
        self.responseBody = responseBody
        lock.unlock()
    }

    static func captured() -> [Capture] {
        lock.lock()
        defer { lock.unlock() }
        return captures
    }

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
}

final class SideQuestionClientTests: XCTestCase {
    private var session: URLSession!
    private var client: CompanionClient!

    override func setUp() {
        super.setUp()
        SideQuestionStub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SideQuestionStub.self]
        session = URLSession(configuration: configuration)
        client = CompanionClient(
            connection: Connection(name: "Mac", host: "127.0.0.1", port: 8810),
            token: "paired-token",
            session: session
        )
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        client = nil
        super.tearDown()
    }

    // MARK: - Wire

    func testSkillReviewSendsOnlySelectedPlainTextAndDecodesATextOnlyAnswer() async throws {
        SideQuestionStub.reset(responseBody: Data(#"{"text":"Skill draft."}"#.utf8))
        let text = "Check Cafe\u{301}\nThen compare revisions"
        let prompt = MacConversationSkillReview.Prompt(id: Data("prompt-1".utf8), text: text)

        let answer = try await client.reviewSelectedSkillPrompts(botId: "bot-1", threadId: "thread-1", prompts: [prompt])

        XCTAssertEqual(answer, "Skill draft.")
        let requests = SideQuestionStub.captured()
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/api/side-question")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
        XCTAssertEqual(body.keys.sorted(), ["botId", "skillReview", "text", "threadId"])
        XCTAssertEqual(body["botId"] as? String, "bot-1")
        XCTAssertEqual(body["threadId"] as? String, "thread-1")
        XCTAssertEqual(body["text"] as? String, "Review selected prompts")
        let selected = try XCTUnwrap(body["skillReview"] as? [[String: String]])
        XCTAssertEqual(selected.count, 1)
        XCTAssertEqual(selected.first?["id"], "prompt-1")
        let selectedText = try XCTUnwrap(selected.first?["text"])
        XCTAssertEqual(Data(selectedText.utf8), Data(text.utf8))
    }

    func testSkillReviewDoesNotFallBackAfterARefusalOrLegacyReply() async throws {
        let prompt = MacConversationSkillReview.Prompt(id: Data("prompt-1".utf8), text: "Compare revisions")
        for (status, body) in [(400, #"{"error":"Unknown field."}"#), (200, #"{"text":"Legacy summary","sideId":"side-1"}"#)] {
            SideQuestionStub.reset(statusCode: status, responseBody: Data(body.utf8))
            do {
                _ = try await client.reviewSelectedSkillPrompts(botId: "bot-1", threadId: "thread-1", prompts: [prompt])
                XCTFail("Expected the unsupported reply to be refused")
            } catch {
                XCTAssertEqual(SideQuestionStub.captured().count, 1)
            }
        }
    }

    func testAQuestionCarriesOnlyTheThreeFieldsTheHarnessReads() async throws {
        SideQuestionStub.reset(responseBody: Data(#"{"sideId":"side-1","text":"It is the router."}"#.utf8))

        let answer = try await client.askSideQuestion(botId: "bot-1", threadId: "thread-1", text: "What is this?")

        let captures = SideQuestionStub.captured()
        XCTAssertEqual(captures.count, 1)
        let request = try XCTUnwrap(captures.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/api/side-question")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
        XCTAssertEqual(body.keys.sorted(), ["botId", "text", "threadId"])
        XCTAssertEqual(body["botId"] as? String, "bot-1")
        XCTAssertEqual(body["threadId"] as? String, "thread-1")
        XCTAssertEqual(body["text"] as? String, "What is this?")
        XCTAssertEqual(answer.sideId, "side-1")
        XCTAssertEqual(answer.text, "It is the router.")
    }

    func testAFollowUpCarriesItsSideId() async throws {
        SideQuestionStub.reset(responseBody: Data(#"{"sideId":"side-1","text":"And that."}"#.utf8))

        _ = try await client.askSideQuestion(botId: "bot-1", threadId: "thread-1", text: "And this?", sideId: "side-1")

        let request = try XCTUnwrap(SideQuestionStub.captured().first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
        XCTAssertEqual(body.keys.sorted(), ["botId", "sideId", "text", "threadId"])
        XCTAssertEqual(body["sideId"] as? String, "side-1")
    }

    func testADismissalEndsTheSideQuestionAndNamesItsOwner() async throws {
        SideQuestionStub.reset(responseBody: Data("{}".utf8))

        try await client.dropSideQuestion(botId: "bot-1", threadId: "thread-1", sideId: "side-1")

        let captures = SideQuestionStub.captured()
        XCTAssertEqual(captures.count, 1)
        let request = try XCTUnwrap(captures.first)
        XCTAssertEqual(request.method, "DELETE")
        XCTAssertEqual(request.path, "/api/side-question/side-1")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.body)) as? [String: Any])
        XCTAssertEqual(body.keys.sorted(), ["botId", "threadId"])
        XCTAssertEqual(body["botId"] as? String, "bot-1")
        XCTAssertEqual(body["threadId"] as? String, "thread-1")
    }

    func testARefusedSideQuestionCarriesTheHarnessSentence() async throws {
        SideQuestionStub.reset(
            statusCode: 409,
            responseBody: Data(#"{"error":"That side question is still being answered."}"#.utf8)
        )

        do {
            _ = try await client.askSideQuestion(botId: "bot-1", threadId: "thread-1", text: "What is this?")
            XCTFail("a 409 must throw")
        } catch let error as APIError {
            XCTAssertEqual(error.errorDescription, "That side question is still being answered.")
        }
        XCTAssertEqual(SideQuestionStub.captured().count, 1, "a refusal is not retried")
    }

    func testAnEmptyQuestionNeverReachesTheComputer() async throws {
        do {
            _ = try await client.askSideQuestion(botId: "bot-1", threadId: "thread-1", text: "   ")
            XCTFail("an empty question must throw")
        } catch let error as SideQuestionError {
            XCTAssertEqual(error, .emptyQuestion)
        }
        XCTAssertEqual(SideQuestionStub.captured().count, 0)
    }
}
#endif
