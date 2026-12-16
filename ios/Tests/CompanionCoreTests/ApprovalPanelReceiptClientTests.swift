import Foundation
import XCTest
@testable import CompanionCore

final class ApprovalPanelReceiptClientTests: XCTestCase {
    func testPanelReportsUnavailableEvenWhenTheHTTPStatusIsSuccessful() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let client = makeClient("unavailable", session: session)
        do {
            try await client.respond(threadId: "thread", requestId: "request", behavior: "allow", verifiesDelivery: true)
            XCTFail("An unavailable outcome must not dismiss the approval panel")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("wasn’t delivered"))
        }

        // Existing chat and peer callers retain their status-only contract.
        try await client.respond(threadId: "thread", requestId: "request", behavior: "allow")
    }

    func testPanelAcceptsCurrentConfirmationsAndLegacySuccess() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        for (scenario, behavior, message) in [
            ("allowed", "allow", nil), ("rejected", "deny", nil), ("answered", "answer", "choice"),
            ("legacy", "allow", nil), ("empty", "allow", nil)
        ] as [(String, String, String?)] {
            try await makeClient(scenario, session: session).respond(
                threadId: "thread", requestId: "request", behavior: behavior, message: message, verifiesDelivery: true
            )
        }
    }

    func testPanelDoesNotTreatAnAlreadySettledOrMismatchedReplyAsConfirmation() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        for scenario in ["settled", "rejected", "refused"] {
            do {
                try await makeClient(scenario, session: session).respond(
                    threadId: "thread", requestId: "request", behavior: "allow", verifiesDelivery: true
                )
                XCTFail("\(scenario) did not confirm delivery")
            } catch let error as APIError {
                guard case .transport = error else {
                    return XCTFail("Expected a visible delivery error for \(scenario)")
                }
            }
        }
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ApprovalPanelReceiptURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func makeClient(_ scenario: String, session: URLSession) -> CompanionClient {
        CompanionClient(
            connection: Connection(name: "Approval Fixture", host: "\(scenario).approval-panel.test", port: 8810),
            token: "fixture-token", session: session
        )
    }
}

private final class ApprovalPanelReceiptURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host?.hasSuffix(".approval-panel.test") == true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, request.httpMethod == "POST", url.path == "/api/threads/thread/respond",
              let scenario = url.host?.split(separator: ".").first else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        let fixture: (status: Int, body: String)
        switch scenario {
        case "unavailable": fixture = (200, #"{"ok":true,"outcome":"unavailable"}"#)
        case "allowed": fixture = (200, #"{"ok":true,"outcome":"allowed-once"}"#)
        case "rejected": fixture = (200, #"{"ok":true,"outcome":"rejected"}"#)
        case "answered": fixture = (200, #"{"ok":true,"outcome":"answered"}"#)
        case "legacy": fixture = (200, #"{"ok":true}"#)
        case "empty": fixture = (204, "")
        case "settled": fixture = (200, #"{"ok":true,"outcome":"allowed-once","alreadySettled":true}"#)
        case "refused": fixture = (200, #"{"ok":false}"#)
        default: fixture = (404, "{}")
        }
        guard let response = HTTPURLResponse(
            url: url, statusCode: fixture.status, httpVersion: nil, headerFields: ["Content-Type": "application/json"]
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !fixture.body.isEmpty { client?.urlProtocol(self, didLoad: Data(fixture.body.utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
