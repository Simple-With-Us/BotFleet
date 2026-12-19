#if os(macOS)
import Foundation
import XCTest
@testable import CompanionCore

private final class SelectedRoutineRequestStub: URLProtocol, @unchecked Sendable {
    struct Capture {
        let url: URL?
        let method: String?
        let body: Data?
    }

    private static let lock = NSLock()
    private static var calls: [Capture] = []
    private static var reply = Data()
    private static var status = 200
    private static var replyURL: URL?

    static var captures: [Capture] { lock.withLock { calls } }

    static func reset(reply: Data = Data(), status: Int = 200, url: URL? = nil) {
        lock.withLock {
            calls = []
            self.reply = reply
            self.status = status
            replyURL = url
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let captured = Capture(url: request.url, method: request.httpMethod, body: Self.body(of: request))
        let (reply, status, replyURL) = Self.lock.withLock {
            Self.calls.append(captured)
            return (Self.reply, Self.status, Self.replyURL)
        }
        guard let url = replyURL ?? request.url, let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func body(of request: URLRequest) -> Data? {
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
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}

final class SelectedRoutineCancellationTests: XCTestCase {
    private var session: URLSession!
    private var client: CompanionClient!

    private let waiting = RoutineRun(
        id: "9db2653d-181a-4a2d-b1ab-f7aedb743405",
        routineId: "routine-a", routineName: "Routine A", prompt: "Private prompt",
        durationMinutes: 10, botId: "bot-a", runOn: "bot", scheduledFor: 1_700_000_000_100,
        status: "waiting", manual: true, triggerSource: nil, threadId: "thread-a",
        startedAt: 1_700_000_000_200, finishedAt: nil, output: nil, error: nil,
        createdAt: 1_700_000_000_000, seenAt: nil
    )

    override func setUp() {
        super.setUp()
        SelectedRoutineRequestStub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SelectedRoutineRequestStub.self]
        session = URLSession(configuration: configuration)
        client = CompanionClient(
            connection: Connection(name: "Test", host: "127.0.0.1", port: 8810),
            token: "fixture-pairing-token", session: session
        )
    }

    override func tearDown() {
        session.invalidateAndCancel()
        client = nil
        session = nil
        super.tearDown()
    }

    func testWaitingRunSendsOnlyExpectedRunAndReturnsSettledReceipt() async throws {
        let receipt = cancelled(waiting)
        try stub(receipt, interruption: "requested")
        let result = try await client.cancelSelectedRoutineRun(waiting)
        XCTAssertEqual(result, receipt)
        try assertRequest(for: waiting, additionallyExpecting: [
            "threadId": "thread-a", "startedAt": 1_700_000_000_200.0,
        ])
    }

    func testQueuedRunOmitsThreadAndStartTime() async throws {
        var queued = waiting
        queued.status = "queued"
        queued.threadId = nil
        queued.startedAt = nil
        let receipt = cancelled(queued)
        try stub(receipt, interruption: "not-needed")
        let result = try await client.cancelSelectedRoutineRun(queued)
        XCTAssertEqual(result, receipt)
        try assertRequest(for: queued)
    }

    func testSettledRunAndInvalidIDAreRejectedBeforeSending() async {
        var invalid = waiting
        invalid.id = "../other-run"
        for selected in [cancelled(waiting), invalid] {
            await assertRejected(selected, reason: "settled status or invalid ID")
        }
        XCTAssertTrue(SelectedRoutineRequestStub.captures.isEmpty)
    }

    func testOnlyHTTP200IsAReceipt() async throws {
        for status in [202, 409] {
            try stub(cancelled(waiting), status: status)
            await assertRejected(waiting, reason: "HTTP \(status)")
            XCTAssertEqual(SelectedRoutineRequestStub.captures.count, 1)
        }
    }

    func testChangedRunOrIncompleteReceiptIsRejected() async throws {
        let changes: [(String, (inout RoutineRun) -> Void)] = [
            ("run ID", { $0.id = "973ffe19-29db-42b0-825e-a1ed8d622a05" }),
            ("bot ID", { $0.botId = "other-bot" }),
            ("thread ID", { $0.threadId = "other-thread" }),
            ("schedule", { $0.scheduledFor += 1 }),
            ("status", { $0.status = "running" }),
            ("missing finish time", { $0.finishedAt = nil }),
            ("nonpositive finish time", { $0.finishedAt = 0 }),
        ]
        for (field, change) in changes {
            var receipt = cancelled(waiting)
            change(&receipt)
            try stub(receipt)
            await assertRejected(waiting, reason: field)
            XCTAssertEqual(SelectedRoutineRequestStub.captures.count, 1)
        }
    }

    func testReceiptFromChangedResponseURLIsRejected() async throws {
        let changedURL = try XCTUnwrap(URL(string: "http://127.0.0.1:8810/api/other"))
        try stub(cancelled(waiting), url: changedURL)
        await assertRejected(waiting, reason: "changed response URL")
        XCTAssertEqual(SelectedRoutineRequestStub.captures.count, 1)
    }

    func testUnconfirmedInterruptionReportsPartialUncertaintyAfterMatchingReceiptOnly() async throws {
        try stub(cancelled(waiting), interruption: "unconfirmed")
        do {
            _ = try await client.cancelSelectedRoutineRun(waiting)
            XCTFail("Expected uncertainty for an unconfirmed active conversation")
        } catch let error as APIError {
            guard case let .transport(message) = error else {
                return XCTFail("Expected a transport error")
            }
            XCTAssertTrue(message.contains("scheduler cancelled the run"))
            XCTAssertTrue(message.contains("conversation may still be running"))
            XCTAssertTrue(message.contains("Check the conversation"))
        }
        XCTAssertEqual(SelectedRoutineRequestStub.captures.count, 1)

        var mismatched = cancelled(waiting)
        mismatched.id = "973ffe19-29db-42b0-825e-a1ed8d622a05"
        try stub(mismatched, interruption: "unconfirmed")
        do {
            _ = try await client.cancelSelectedRoutineRun(waiting)
            XCTFail("Accepted a mismatched unconfirmed receipt")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("conversation may still be running"))
        }
        XCTAssertEqual(SelectedRoutineRequestStub.captures.count, 1)
    }

    func testInterruptionMustMatchRunState() async throws {
        try stub(cancelled(waiting), interruption: "prevented")
        _ = try await client.cancelSelectedRoutineRun(waiting)
        XCTAssertEqual(SelectedRoutineRequestStub.captures.count, 1)

        var queued = waiting
        queued.status = "queued"
        queued.threadId = nil
        queued.startedAt = nil
        try stub(cancelled(queued), interruption: "requested")
        await assertRejected(queued, reason: "queued run with active interruption")
        XCTAssertEqual(SelectedRoutineRequestStub.captures.count, 1)

        try stub(cancelled(waiting), interruption: "not-needed")
        await assertRejected(waiting, reason: "active run with queued interruption")
        XCTAssertEqual(SelectedRoutineRequestStub.captures.count, 1)

        try stub(cancelled(waiting), interruption: "unknown")
        await assertRejected(waiting, reason: "unknown interruption status")
        XCTAssertEqual(SelectedRoutineRequestStub.captures.count, 1)

        let runJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(cancelled(waiting)))
        let missingStatus = try JSONSerialization.data(withJSONObject: ["run": runJSON])
        SelectedRoutineRequestStub.reset(reply: missingStatus)
        await assertRejected(waiting, reason: "missing interruption status")
        XCTAssertEqual(SelectedRoutineRequestStub.captures.count, 1)
    }

    private func cancelled(_ run: RoutineRun) -> RoutineRun {
        var receipt = run
        receipt.status = "cancelled"
        receipt.finishedAt = 1_700_000_000_300
        return receipt
    }

    private func stub(_ receipt: RoutineRun, interruption: String = "requested", status: Int = 200, url: URL? = nil) throws {
        let body = try JSONSerialization.data(withJSONObject: [
            "run": try JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt)),
            "interruption": interruption,
        ])
        SelectedRoutineRequestStub.reset(reply: body, status: status, url: url)
    }

    private func assertRejected(_ run: RoutineRun, reason: String) async {
        do {
            _ = try await client.cancelSelectedRoutineRun(run)
            XCTFail("Accepted an invalid cancellation for \(reason)")
        } catch {
            // Rejection is the contract shared by all failure cases.
        }
    }

    private func assertRequest(for run: RoutineRun, additionallyExpecting extra: [String: Any] = [:]) throws {
        let calls = SelectedRoutineRequestStub.captures
        XCTAssertEqual(calls.count, 1)
        let call = try XCTUnwrap(calls.first)
        XCTAssertEqual(call.method, "POST")
        XCTAssertEqual(call.url?.path, "/api/routine-runs/\(run.id)/cancel-selected")
        XCTAssertNil(call.url?.query)

        var expected: [String: Any] = [
            "id": run.id, "botId": run.botId, "routineId": run.routineId, "createdAt": run.createdAt,
            "scheduledFor": run.scheduledFor, "runOn": run.runOn, "status": run.status,
        ]
        expected.merge(extra) { _, value in value }
        let body = try XCTUnwrap(call.body)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? NSDictionary)
        XCTAssertEqual(json, ["expectedRun": expected] as NSDictionary)
    }
}
#endif
