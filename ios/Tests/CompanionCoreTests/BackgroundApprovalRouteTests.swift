import Foundation
import XCTest
@testable import CompanionCore
#if canImport(Network)
import Network
#endif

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
        var status = 200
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
        case ("server.example", "/api/companion/endpoints"):
            XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
            payload = #"{"approvalPairingId":"server-device"}"#
        case ("revoked.example", "/api/companion/endpoints"):
            XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
            status = 401
            payload = #"{"error":"Pair this device again."}"#
        default:
            XCTFail("Outside the authorized pairing or unexpected route")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(payload.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class TypedReplyRouteProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(url.host, "origin.example")
        XCTAssertEqual(url.path, "/api/threads/thread/respond")
        XCTAssertEqual(url.query, "expectedQuestionId=original-message")
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"ok":true,"outcome":"answered"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class BackgroundApprovalRouteTests: XCTestCase {
    func testTypedNotificationPostsTheMessageAnchorWithoutReplyTextInTheURL() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TypedReplyRouteProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let endpoint = try XCTUnwrap(CompanionEndpoint(url: "https://origin.example", kind: .hosted, priority: 0))
        let connection = Connection(id: "original", name: "Original", host: endpoint.host, port: 443,
                                    activeEndpoint: endpoint, endpoints: [endpoint], allowedRouteKinds: [.hosted])
        let target = try XCTUnwrap(NotificationTarget.fromRemoteUserInfo([
            "botId": "bot", "threadId": "thread", "requestId": "request", "kind": "question",
            "messageId": "original-message", "textReply": true, "approvalPairingId": "this-device"
        ]))
        let reply = "Café + green"
        let addressed = try XCTUnwrap(LiveActivityApprovalTarget(question: target, reply: reply))
        let client = CompanionClient(connection: connection, token: "fixture", session: session)
        let delivered = try await client.respondToLiveActivity(addressed, answer: .answer(reply))
        XCTAssertTrue(delivered)
    }

    func testOpeningRelayedQuestionFindsMacWhenServerSelectedAndRefusesUnknownOrAmbiguousStamp() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ApprovalRouteProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        func pairing(_ name: String, _ url: String) throws -> CompanionClient {
            let endpoint = try XCTUnwrap(CompanionEndpoint(url: url, kind: .hosted, priority: 0))
            let saved = Connection(id: name, name: name, host: endpoint.host, port: 443,
                                   activeEndpoint: endpoint, endpoints: [endpoint], allowedRouteKinds: [.hosted])
            return CompanionClient(connection: saved, token: "fixture-\(name)", session: session)
        }
        let server = try pairing("Linux", "https://server.example")
        let mac = try pairing("Mac", "https://online.example")
        let other = try pairing("Other", "https://online.example")
        let target = await CompanionClient.approvalOpenRoute(deviceID: "this-device", among: [server, mac])
        XCTAssertEqual(target?.connection.id, "Mac")
        let unknown = await CompanionClient.approvalOpenRoute(deviceID: "unknown", among: [server, mac])
        let ambiguous = await CompanionClient.approvalOpenRoute(deviceID: "this-device", among: [other, mac])
        XCTAssertNil(unknown)
        XCTAssertNil(ambiguous)
        XCTAssertEqual(server.connection.id, "Linux")
    }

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

    func testArtworkDiscoveryDistinguishesRevocationFromAnUnmatchedStamp() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ApprovalRouteProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let target = try XCTUnwrap(LiveActivityApprovalTarget(
            pairingID: "this-device", botID: "bot", threadID: "thread", requestID: "request",
            choice: "Deny", isPermission: true, messageID: "message"
        ))
        func client(_ hostname: String) throws -> CompanionClient {
            let endpoint = try XCTUnwrap(CompanionEndpoint(url: "https://\(hostname)", kind: .hosted, priority: 0))
            let connection = Connection(id: "original", name: "Mac", host: endpoint.host, port: 443,
                                        activeEndpoint: endpoint, endpoints: [endpoint], allowedRouteKinds: [.hosted])
            return CompanionClient(connection: connection, token: "fixture", session: session)
        }
        let valid = try await client("online.example").routeForPushedApprovalArtwork(target)
        XCTAssertEqual(valid?.connection.id, "original")
        let mismatch = try await client("server.example").routeForPushedApprovalArtwork(target)
        XCTAssertNil(mismatch)
        do {
            _ = try await client("revoked.example").routeForPushedApprovalArtwork(target)
            XCTFail("The paired host rejected these credentials")
        } catch let error as APIError {
            XCTAssertTrue(error.isUnauthorized)
        }
    }

    #if canImport(Network)
    func testLiveActivityTokenRefusesRedirectFromForegroundClient() async throws {
        let path = "/api/companion/live-activity-token"
        let fixture = try ApprovalLoopbackServer(redirecting: [path])
        defer { fixture.stop() }
        let client = try await loopbackClient(fixture)
        await expectRedirectRefused {
            try await client.registerLiveActivityToken(String(repeating: "01", count: 32), kind: .pushToStart)
        }
        XCTAssertEqual(fixture.requests, [.init(method: "POST", path: path, authenticated: true)])
    }

    func testBackgroundHealthProbeRejectsARealRedirect() async throws {
        let redirecting = try ApprovalLoopbackServer(redirecting: ["/api/health"])
        defer { redirecting.stop() }
        let endpoint = try await redirecting.endpoint(priority: 0)
        let connection = Connection(id: "original", name: "Mac", host: endpoint.host, port: endpoint.port,
                                    activeEndpoint: endpoint, endpoints: [endpoint], allowedRouteKinds: [.lan],
                                    allowedLocalRouteURLs: [endpoint.url])
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }

        let strict = await CompanionClient.healthy(connection, session: session, timeout: 2, requiresDirectResponse: true)
        XCTAssertFalse(strict)
        XCTAssertEqual(redirecting.requests, [.init(method: "GET", path: "/api/health", authenticated: false)])
        let ordinary = await CompanionClient.healthy(connection, session: session, timeout: 2, requiresDirectResponse: false)
        XCTAssertTrue(ordinary)
        XCTAssertEqual(redirecting.requests.last?.path, "/redirect-target/api/health")
    }

    func testBackgroundMetadataRejectsRedirectForAPushedNotificationAction() async throws {
        let fixture = try ApprovalLoopbackServer(redirecting: ["/api/companion/endpoints"])
        defer { fixture.stop() }
        let client = try await loopbackClient(fixture)
        let notification = try XCTUnwrap(NotificationTarget(
            botId: "bot", threadId: "thread", requestId: "request", kind: "approval",
            approvalPairing: .remote("this-device")
        ))
        let target = try XCTUnwrap(notification.approvalTarget(approve: false))

        let route = await client.routeForBackgroundApproval(target)
        XCTAssertNil(route)
        XCTAssertEqual(fixture.requests, [.init(method: "GET", path: "/api/companion/endpoints", authenticated: true)])
    }

    func testBackgroundSnapshotAndVerdictNeverFollowRedirects() async throws {
        let paths = ["/api/bots", "/api/threads/thread/messages", "/api/threads/thread/respond"]
        let fixture = try ApprovalLoopbackServer(redirecting: Set(paths))
        defer { fixture.stop() }
        let client = try await loopbackClient(fixture)
        let target = try localTarget()
        let candidate = await client.routeForBackgroundApproval(target)
        let route = try XCTUnwrap(candidate)

        await expectRedirectRefused { _ = try await route.fleet(messages: 0) }
        await expectRedirectRefused { _ = try await route.messages(threadId: "thread", limit: 200) }
        await expectRedirectRefused { _ = try await route.respondToLiveActivity(target, answer: .deny) }
        XCTAssertEqual(fixture.requests, [
            .init(method: "GET", path: paths[0], authenticated: true),
            .init(method: "GET", path: paths[1], authenticated: true),
            .init(method: "POST", path: paths[2], authenticated: true),
        ])

        let foreground = try await client.fleet(messages: 0)
        XCTAssertTrue(foreground.bots.isEmpty)
        XCTAssertEqual(fixture.requests.last?.path, "/redirect-target/api/bots")
    }

    func testPushedApprovalAvatarIsReadOnlyAndNeverFollowsRedirects() async throws {
        let path = "/api/attachments/chosen.png"
        let fixture = try ApprovalLoopbackServer(redirecting: [path])
        defer { fixture.stop() }
        let client = try await loopbackClient(fixture)
        let target = try XCTUnwrap(LiveActivityApprovalTarget(
            pairingID: "this-device", botID: "bot", threadID: "thread", requestID: "request",
            choice: "Deny", isPermission: true, messageID: "message"
        ))
        let candidate = try await client.routeForPushedApprovalArtwork(target)
        let route = try XCTUnwrap(candidate)
        await expectRedirectRefused { _ = try await route.approvalAvatar(path: path) }
        XCTAssertEqual(fixture.requests, [
            .init(method: "GET", path: "/api/companion/endpoints", authenticated: true),
            .init(method: "GET", path: path, authenticated: true),
        ])
    }

    func testPushedApprovalAvatarAcceptsBoundedBytesAndRefusesMissingOrOversizeAssets() async throws {
        let fixture = try ApprovalLoopbackServer()
        defer { fixture.stop() }
        let client = try await loopbackClient(fixture)
        let target = try XCTUnwrap(LiveActivityApprovalTarget(
            pairingID: "this-device", botID: "bot", threadID: "thread", requestID: "request",
            choice: "Deny", isPermission: true, messageID: "message"
        ))
        let candidate = try await client.routeForPushedApprovalArtwork(target)
        let route = try XCTUnwrap(candidate)
        let served = try await route.approvalAvatar(path: "/api/attachments/chosen.png")
        XCTAssertEqual(served, Data("fixture-image".utf8))
        do {
            _ = try await route.approvalAvatar(path: "/api/attachments/missing.png")
            XCTFail("Missing art should leave the fallback in place")
        } catch APIError.status(code: 404, message: _) {}
        do {
            _ = try await route.approvalAvatar(path: "/api/attachments/huge.png")
            XCTFail("An oversized avatar should be rejected before collecting any bytes")
        } catch APIError.badURL {}
        do {
            _ = try await route.approvalAvatar(path: "/api/attachments/../outside.png")
            XCTFail("An ambiguous path should be rejected before sending a request")
        } catch APIError.badURL {}
        XCTAssertEqual(fixture.requests.map(\.path), [
            "/api/companion/endpoints", "/api/attachments/chosen.png", "/api/attachments/missing.png", "/api/attachments/huge.png",
        ])
        XCTAssertTrue(fixture.requests.allSatisfy { $0.method == "GET" && $0.authenticated })
    }

    private func localTarget() throws -> LiveActivityApprovalTarget {
        try XCTUnwrap(LiveActivityApprovalTarget(pairingID: "local:original", botID: "bot", threadID: "thread",
                                                 requestID: "request", choice: "Deny", isPermission: true))
    }

    private func loopbackClient(_ server: ApprovalLoopbackServer) async throws -> CompanionClient {
        let endpoint = try await server.endpoint(priority: 0)
        let connection = Connection(id: "original", name: "Mac", host: endpoint.host, port: endpoint.port,
                                    activeEndpoint: endpoint, endpoints: [endpoint], allowedRouteKinds: [.lan],
                                    allowedLocalRouteURLs: [endpoint.url])
        return CompanionClient(connection: connection, token: "fixture")
    }

    private func expectRedirectRefused(_ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("The answer flow followed a redirect")
        } catch APIError.status(code: 307, message: _) {
            // The original server's refusal reached the caller untouched.
        } catch {
            XCTFail("Unexpected redirect result: \(error)")
        }
    }
    #endif
}

#if canImport(Network)
private final class ApprovalLoopbackServer: @unchecked Sendable {
    struct Request: Equatable, Sendable {
        let method: String
        let path: String
        let authenticated: Bool
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "bf.approval-redirect.test")
    private let redirecting: Set<String>
    private let lock = NSLock()
    private var recorded: [Request] = []

    var requests: [Request] { lock.withLock { recorded } }

    init(redirecting: Set<String> = []) throws {
        self.redirecting = redirecting
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters, on: .any)
    }

    func endpoint(priority: Int) async throws -> CompanionEndpoint {
        let ready = XCTestExpectation(description: "Loopback listener is ready")
        listener.stateUpdateHandler = { state in if case .ready = state { ready.fulfill() } }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: self.queue)
            self.receive(on: connection, buffer: Data())
        }
        listener.start(queue: queue)
        let result = await XCTWaiter.fulfillment(of: [ready], timeout: 3)
        XCTAssertEqual(result, .completed)
        let port = try XCTUnwrap(listener.port?.rawValue)
        return try XCTUnwrap(CompanionEndpoint(url: "http://127.0.0.1:\(port)", kind: .lan, priority: priority))
    }

    func stop() { listener.cancel() }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8_192) { [weak self] chunk, _, complete, error in
            guard let self, error == nil else { connection.cancel(); return }
            let bytes = buffer + (chunk ?? Data())
            guard bytes.count <= 8_192 else { connection.cancel(); return }
            let delimiter = Data([13, 10, 13, 10])
            if let end = bytes.range(of: delimiter),
               let header = String(data: bytes.prefix(end.lowerBound), encoding: .utf8) {
                let lines = header.components(separatedBy: "\r\n")
                let contentLength = lines.compactMap { line -> Int? in
                    guard line.lowercased().hasPrefix("content-length:") else { return nil }
                    return Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces))
                }.first ?? 0
                if bytes.count - end.upperBound >= contentLength {
                    self.respond(on: connection, headers: lines)
                    return
                }
            }
            if complete { connection.cancel() }
            else { self.receive(on: connection, buffer: bytes) }
        }
    }

    private func respond(on connection: NWConnection, headers: [String]) {
        guard let line = headers.first?.split(separator: " "), line.count == 3,
              let path = line[1].split(separator: "?", maxSplits: 1).first else { connection.cancel(); return }
        let request = Request(method: String(line[0]), path: String(path),
                              authenticated: headers.contains { $0.lowercased().hasPrefix("authorization:") })
        lock.withLock { recorded.append(request) }
        let prefix = "/redirect-target"
        let response: String
        if redirecting.contains(request.path) {
            response = "HTTP/1.1 307 Temporary Redirect\r\nLocation: \(prefix)\(request.path)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        } else if request.path == "/api/attachments/chosen.png" {
            let payload = "fixture-image"
            response = "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: \(payload.utf8.count)\r\nConnection: close\r\n\r\n\(payload)"
        } else if request.path == "/api/attachments/missing.png" {
            response = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        } else if request.path == "/api/attachments/huge.png" {
            response = "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: \(ChatAttachments.imageMaxBytes + 1)\r\nConnection: close\r\n\r\n"
        } else {
            let route = request.path.hasPrefix(prefix) ? String(request.path.dropFirst(prefix.count)) : request.path
            let payload: String
            switch route {
            case "/api/health": payload = #"{"app":"BotFleet","ready":true}"#
            case "/api/companion/endpoints": payload = #"{"approvalPairingId":"this-device"}"#
            case "/api/bots": payload = #"{"bots":[],"groups":[]}"#
            case "/api/threads/thread/messages": payload = #"{"messages":[],"hasMore":false}"#
            case "/api/threads/thread/respond": payload = #"{"ok":true,"outcome":"rejected"}"#
            default: payload = "{}"
            }
            response = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(payload.utf8.count)\r\nConnection: close\r\n\r\n\(payload)"
        }
        var wire = Data(response.utf8)
        if request.path == "/api/attachments/huge.png", !redirecting.contains(request.path) {
            // A truncated response can fail at the transport before URLSession
            // delivers its headers.  Offer the declared body so the client must
            // enforce the size limit itself.
            wire.append(Data(repeating: 0, count: ChatAttachments.imageMaxBytes + 1))
        }
        connection.send(content: wire, completion: .contentProcessed { _ in connection.cancel() })
    }
}
#endif
