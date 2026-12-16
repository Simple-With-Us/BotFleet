import Foundation
import XCTest
@testable import CompanionCore

private final class ApprovalRouteProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, request.httpMethod == "GET" else {
            XCTFail("Discovery must not send a verdict")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let payload: String
        switch (url.host, url.path) {
        case ("asleep.example", "/api/health"):
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        case ("online.example", "/api/health"):
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            payload = #"{"app":"BotFleet","ready":true}"#
        case ("online.example", "/api/companion/endpoints"):
            XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertLessThanOrEqual(request.timeoutInterval, 2)
            payload = #"{"approvalPairingId":"this-device"}"#
        default:
            XCTFail("Outside the authorized pairing or unexpected route")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

final class BackgroundApprovalRouteTests: XCTestCase {
    func testReadOnlyDiscoveryStaysWithinTheOriginalPairingForLocalAndPushedCards() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ApprovalRouteProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let routes = [
            try XCTUnwrap(CompanionEndpoint(url: "https://asleep.example", kind: .hosted, priority: 0)),
            try XCTUnwrap(CompanionEndpoint(url: "https://online.example", kind: .hosted, priority: 1)),
            try XCTUnwrap(CompanionEndpoint(url: "http://192.0.2.34:8810", kind: .lan, priority: 2)),
        ]
        let bridge = try XCTUnwrap(Connection.parse("https://other-pairing.example"))
        let connection = Connection(id: "original", name: "Mac", host: routes[0].host, port: 443,
                                    activeEndpoint: routes[0], endpoints: routes, allowedRouteKinds: [.hosted],
                                    bridge: bridge)
        let client = CompanionClient(connection: connection, token: "fixture", session: session)
        for stamp in ["local:original", "this-device", "local:replacement", "wrong-device"] {
            let target = try XCTUnwrap(LiveActivityApprovalTarget(
                pairingID: stamp, botID: "bot", threadID: "thread", requestID: "request",
                choice: "Deny", isPermission: true
            ))
            let result = await client.routeForBackgroundApproval(target)
            if stamp == "local:original" || stamp == "this-device" {
                XCTAssertEqual(result?.connection.id, "original")
                XCTAssertEqual(result?.connection.activeEndpoint, routes[1])
            } else {
                XCTAssertNil(result)
            }
        }
        XCTAssertEqual(client.connection.activeEndpoint, routes[0])
    }
}
