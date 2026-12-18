#if os(macOS)
import Foundation
import XCTest
@testable import CompanionCore

final class MacConversationStepsWireTests: XCTestCase {
    private let timestamp = "2026-12-18T16:30:45.123Z"

    func testTrajectoryReadsOnlyBoundedRuntimeFields() async throws {
        let payload = try page(entries: [
            entry(overrides: [
                "type": "item.started", "itemType": "tool", "title": "Read File", "target": "README.md",
                "usage": "unrelated metadata", "text": ["unrelated": "metadata"],
                "arguments": "fixture arguments", "raw": ["payload": "fixture native data"],
            ]),
            entry(overrides: [
                "eventId": "event-2", "type": "turn.completed", "ok": true,
                "usage": ["input": 42], "stopReason": NSNull(),
            ]),
        ], older: true, totalRuntime: 8)

        try await withFixture(body: payload) { client, fixture in
            let result = try await client.conversationSteps(threadID: "thread-1", limit: 100)
            XCTAssertEqual(result.events.map(\.eventId), ["event-1", "event-2"])
            XCTAssertTrue(result.older)
            XCTAssertEqual(result.totalRuntime, 8)
            XCTAssertEqual(result.events[0].target, "README.md")
            XCTAssertNil(result.events[0].usage)
            XCTAssertNil(result.events[0].text)
            XCTAssertEqual(result.events[1].usage?.input, 42)
            XCTAssertNil(result.events[1].usage?.output)
            let request = try XCTUnwrap(fixture.requests().first)
            XCTAssertEqual(fixture.requests().count, 1)
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/api/threads/thread-1/events")
            XCTAssertEqual(request.url?.query, "view=trajectory&limit=100")
            XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        }
    }

    func testUnexpectedOptionalMetadataKeepsTheSurroundingStepsReadable() async throws {
        let payload = try page(entries: [
            entry(overrides: ["title": "Read File", "target": ["name": "unknown"]]),
            entry(overrides: ["eventId": "event-2", "type": "item.completed", "detail": 42, "ok": "yes"]),
            entry(overrides: ["eventId": "event-3", "type": "turn.completed", "usage": "unknown", "ok": false]),
        ])
        try await withFixture(body: payload) { client, _ in
            let events = try await client.conversationSteps(threadID: "thread-1", limit: 3).events
            XCTAssertEqual(events.map(\.eventId), ["event-1", "event-2", "event-3"])
            guard events.count == 3 else { return }
            XCTAssertEqual(events[0].title, "Read File")
            XCTAssertNil(events[0].target)
            XCTAssertNil(events[1].detail)
            XCTAssertNil(events[1].ok)
            XCTAssertNil(events[2].usage)
            XCTAssertEqual(events[2].ok, false)
        }
    }

    func testRejectsMismatchedThreadNativeEntriesAndMalformedTrajectory() async throws {
        let malformedPages = try [
            page(entries: [entry(overrides: ["threadId": "THREAD-1"])]),
            page(entries: [entry(overrides: ["turnId": 10])]),
            page(entries: [entry(overrides: ["itemId": ["name": "guess"]])]),
            page(entries: [entry(overrides: ["type": "turn.completed", "usage": ["input": -1]])]),
            page(entries: [entry(kind: "native")]),
            page(native: 1),
            page(entries: [entry(overrides: ["type": "content.delta"])]),
            page(entries: [entry(overrides: ["createdAt": "invalid"], at: "invalid")]),
            page(entries: [entry(
                overrides: ["createdAt": "2026-02-30T16:30:45.123Z"], at: "2026-02-30T16:30:45.123Z"
            )]),
            page(entries: [entry(at: "2026-12-18T16:30:45.124Z")]),
            page(entries: [entry(overrides: ["title": String(repeating: "a", count: 2_001)])]),
            page(entries: [entry(), entry(overrides: ["eventId": "event-2"])]),
            page(entries: [entry()], totalRuntime: 0),
        ]
        for body in malformedPages {
            try await withFixture(body: body) { client, _ in
                do {
                    _ = try await client.conversationSteps(threadID: "thread-1", limit: 1)
                    XCTFail("Invalid trajectory should fail closed")
                } catch let error as APIError {
                    guard case .transport = error else { return XCTFail("Expected invalid trajectory") }
                }
            }
        }
    }

    func testLoadsOnlyExactlyScopedDetailsAndEncodesThePathOnce() async throws {
        let body = try details(overrides: ["itemId": "résumé:1"])
        try await withFixture(body: body) { client, fixture in
            let result = try await client.conversationStepDetails(threadID: "thread-1", turnID: "turn:1", itemID: "résumé:1")
            XCTAssertEqual(result.input?.text, "fixture input")
            XCTAssertEqual(result.input?.length, 13)
            XCTAssertEqual(result.output?.text, "summary")
            XCTAssertEqual(result.output?.length, 100_000)
            XCTAssertEqual(result.output?.truncated, true)
            XCTAssertNil(result.text)
            let request = try XCTUnwrap(fixture.requests().first)
            let url = try XCTUnwrap(request.url)
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            XCTAssertEqual(components.percentEncodedPath, "/api/threads/thread-1/items/r%C3%A9sum%C3%A9:1/io")
            XCTAssertEqual(components.queryItems, [
                URLQueryItem(name: "turnId", value: "turn:1"), URLQueryItem(name: "scope", value: "turn"),
            ])
        }
    }

    func testRejectsUnscopedMismatchedAndOversizedDetails() async throws {
        let malformedDetails = try [
            details(omitting: "threadId"),
            details(omitting: "scopedToTurn"),
            details(omitting: "turnId"),
            details(overrides: ["scopedToTurn": false]),
            details(overrides: ["threadId": "thread-2"]),
            details(overrides: ["itemId": "resume\u{0301}:1"]),
            details(overrides: ["turnId": "turn:2"]),
            details(overrides: ["at": "not a date"]),
            details(overrides: ["output": ["text": "a", "truncated": false, "length": -1]]),
            details(overrides: ["output": ["text": String(repeating: "α", count: 32_769), "truncated": true, "length": 32_769]]),
        ]
        for body in malformedDetails {
            try await withFixture(body: body) { client, _ in
                do {
                    _ = try await client.conversationStepDetails(threadID: "thread-1", turnID: "turn:1", itemID: "resumé:1")
                    XCTFail("Invalid details should fail closed")
                } catch let error as APIError {
                    guard case .transport = error else { return XCTFail("Expected invalid details") }
                }
            }
        }
    }

    func testDecodesInjectedContextWithoutToolFields() async throws {
        let body = try details(
            overrides: [
                "input": NSNull(), "output": NSNull(), "itemId": "ctx-1",
                "text": ["text": "Context summary", "length": 15, "truncated": false],
            ]
        )
        try await withFixture(body: body) { client, _ in
            let result = try await client.conversationStepDetails(threadID: "thread-1", turnID: "turn:1", itemID: "ctx-1")
            XCTAssertNil(result.input)
            XCTAssertNil(result.output)
            XCTAssertEqual(result.text?.text, "Context summary")
            XCTAssertEqual(result.text?.truncated, false)
        }
    }

    func testRejectsInvalidRequestIDsBeforeTransport() async throws {
        try await withFixture(body: page()) { client, fixture in
            for itemID in [".", "..", "step/next", "step\\next", "%2e%2e", "step?next", "step#next"] {
                do {
                    _ = try await client.conversationStepDetails(threadID: "thread-1", turnID: "turn:1", itemID: itemID)
                    XCTFail("Unsafe path segment reached the transport")
                } catch APIError.badURL {}
            }
            do {
                _ = try await client.conversationStepDetails(threadID: "thread-1", turnID: "", itemID: "step-1")
                XCTFail("A turn is required")
            } catch APIError.badURL {}
            do {
                _ = try await client.conversationSteps(threadID: "../thread-1", limit: 10)
                XCTFail("Unsafe thread reached the transport")
            } catch APIError.badURL {}
            do {
                _ = try await client.conversationSteps(threadID: "thread-1", limit: 2_001)
                XCTFail("Invalid limit reached the transport")
            } catch APIError.badURL {}
            XCTAssertTrue(fixture.requests().isEmpty)
        }
    }

    func testRejectsPartialHTTPResponseAndPreservesDetailsNotFound() async throws {
        try await withFixture(body: page(), status: 206) { client, _ in
            do {
                _ = try await client.conversationSteps(threadID: "thread-1", limit: 100)
                XCTFail("A partial HTTP response should fail even when the body is valid")
            } catch let error as APIError {
                guard case .transport = error else { return XCTFail("Expected invalid response") }
            }
        }
        try await withFixture(body: Data(#"{"error":"no input or output was recorded for this step"}"#.utf8), status: 404) { client, _ in
            do {
                _ = try await client.conversationStepDetails(threadID: "thread-1", turnID: "turn:1", itemID: "item-1")
                XCTFail("Missing details should preserve the 404")
            } catch let error as APIError {
                XCTAssertTrue(error.isNotFound)
            }
        }
    }

    private func entry(kind: String = "runtime", overrides: [String: Any] = [:], at: String? = nil) -> [String: Any] {
        let data: [String: Any] = [
            "eventId": "event-1", "threadId": "thread-1", "provider": "codex", "createdAt": timestamp,
            "type": "item.started", "itemType": "tool", "turnId": "turn:1", "itemId": "item-1",
        ]
        return ["kind": kind, "at": at ?? timestamp, "data": data.merging(overrides) { _, value in value }]
    }

    private func page(
        entries: [[String: Any]] = [], older: Bool = false, totalRuntime: Int? = nil, native: Int = 0
    ) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "entries": entries, "total": ["runtime": totalRuntime ?? entries.count, "native": native], "older": older,
        ])
    }

    private func details(overrides: [String: Any] = [:], omitting key: String? = nil) throws -> Data {
        var object: [String: Any] = [
            "threadId": "thread-1", "itemId": "resumé:1", "turnId": "turn:1", "scopedToTurn": true, "at": timestamp,
            "input": ["text": "fixture input", "truncated": false, "length": 13],
            "output": ["text": "summary", "truncated": true, "length": 100_000],
        ]
        object.merge(overrides) { _, value in value }
        if let key { object.removeValue(forKey: key) }
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func withFixture(
        body: Data, status: Int = 200, run: (CompanionClient, MacStepsURLProtocol.Fixture) async throws -> Void
    ) async throws {
        let fixture = MacStepsURLProtocol.Fixture(body: body, status: status)
        let host = "steps-\(UUID().uuidString.lowercased()).invalid"
        MacStepsURLProtocol.register(fixture, for: host)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MacStepsURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            session.invalidateAndCancel()
            MacStepsURLProtocol.register(nil, for: host)
        }
        let client = CompanionClient(
            connection: Connection(name: "Fixture", host: host, port: 8810),
            token: TestFixtures.fakeCompanionToken,
            session: session
        )
        try await run(client, fixture)
    }
}

private final class MacStepsURLProtocol: URLProtocol, @unchecked Sendable {
    final class Fixture: @unchecked Sendable {
        let body: Data
        let status: Int
        private let lock = NSLock()
        private var captured: [URLRequest] = []

        init(body: Data, status: Int) {
            self.body = body
            self.status = status
        }

        func capture(_ request: URLRequest) {
            lock.withLock { captured.append(request) }
        }

        func requests() -> [URLRequest] { lock.withLock { captured } }
    }

    private static let lock = NSLock()
    private static var fixtures: [String: Fixture] = [:]

    static func register(_ fixture: Fixture?, for host: String) {
        lock.withLock { fixtures[host] = fixture }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let fixture = Self.lock.withLock({ Self.fixtures[host] }),
              let response = HTTPURLResponse(
                  url: url, statusCode: fixture.status, httpVersion: "HTTP/1.1",
                  headerFields: ["Content-Type": "application/json"]
              )
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        fixture.capture(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: fixture.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
