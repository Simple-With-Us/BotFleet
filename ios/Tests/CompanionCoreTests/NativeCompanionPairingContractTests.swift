import Foundation
import Testing
@testable import CompanionCore

// MARK: - Client-To-Server Bridge

/// Carries each request the real `CompanionClient` makes into one
/// `NativeCompanionServer` and its answer back, with no socket in between.
/// The server is chosen by the request's host, so tests running in parallel
/// each reach their own server.  Registered only on a test's own ephemeral
/// session, never globally.
private final class NativeServerURLProtocol: URLProtocol, @unchecked Sendable {
    private struct Route {
        let server: NativeCompanionServer
        let extraHeaders: [String: String]
    }

    /// The address a phone on the tailnet would arrive from.  Pairing,
    /// health and endpoints do not depend on it.
    static let phoneAddress = "100.101.102.103"

    private static let lock = NSLock()
    private static var routes: [String: Route] = [:]

    private var serving: Task<Void, Never>?

    /// `extraHeaders` are added to every request after the client's own,
    /// standing in for what a hostile peer or proxy could put on the wire.
    static func register(_ server: NativeCompanionServer, host: String, extraHeaders: [String: String]) {
        lock.lock()
        routes[host] = Route(server: server, extraHeaders: extraHeaders)
        lock.unlock()
    }

    static func unregister(host: String) {
        lock.lock()
        routes[host] = nil
        lock.unlock()
    }

    private static func route(for host: String) -> Route? {
        lock.lock()
        defer { lock.unlock() }
        return routes[host]
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let host = url.host?.lowercased(),
              let route = Self.route(for: host)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let companionRequest = Self.companionRequest(from: request, url: url, extraHeaders: route.extraHeaders)
        let server = route.server
        serving = Task { [weak self] in
            let response = await server.handleRequest(companionRequest)
            guard !Task.isCancelled else { return }
            self?.deliver(response, for: url)
        }
    }

    override func stopLoading() {
        serving?.cancel()
        serving = nil
    }

    private func deliver(_ response: CompanionHTTPResponse, for url: URL) {
        guard let http = HTTPURLResponse(
            url: url,
            statusCode: response.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: response.headers
        ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    /// The request as the server's socket parser would hand it over: the
    /// percent-encoded request target, the client's headers plus the `Host`
    /// a real connection carries, and the body.
    private static func companionRequest(
        from request: URLRequest,
        url: URL,
        extraHeaders: [String: String]
    ) -> CompanionHTTPRequest {
        var target = "/"
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            target = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
            if let query = components.percentEncodedQuery {
                target += "?" + query
            }
        }
        var headers = request.allHTTPHeaderFields ?? [:]
        if let host = url.host {
            headers["Host"] = url.port.map { "\(host):\($0)" } ?? host
        }
        for (name, value) in extraHeaders {
            headers[name] = value
        }
        return CompanionHTTPRequest(
            method: request.httpMethod ?? "GET",
            path: target,
            headers: headers,
            body: body(of: request),
            remoteAddress: phoneAddress
        )
    }

    /// URL loading moves an `httpBody` into `httpBodyStream` before a
    /// protocol sees the request, so read whichever one is there.
    private static func body(of request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { break }
            result.append(buffer, count: count)
        }
        return result.isEmpty ? nil : result
    }
}

/// One server the real client reaches over a stubbed session, at a tailnet
/// host no other test uses.  `close()` runs from a `defer`, which also keeps
/// the harness alive until the test is done with it.
private final class ClientHarness {
    let session: URLSession
    let connection: Connection
    private let host: String

    init(server: NativeCompanionServer, extraHeaders: [String: String] = [:]) {
        let host = "mac-\(UUID().uuidString.lowercased()).tail0000.ts.net"
        NativeServerURLProtocol.register(server, host: host, extraHeaders: extraHeaders)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [NativeServerURLProtocol.self]
        self.host = host
        self.session = URLSession(configuration: configuration)
        self.connection = Connection(name: "Mac", host: host, port: 8810)
    }

    func client(token: String?) -> CompanionClient {
        CompanionClient(connection: connection, token: token, session: session)
    }

    func close() {
        session.invalidateAndCancel()
        NativeServerURLProtocol.unregister(host: host)
    }
}

/// A clock a test moves by hand, so expiry is exact instead of slept for.
private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

private enum PairingFixture {
    static let code = "482913"
    static let wrongCode = "000000"
    static let qrCredential = "omb_pair_" + String(repeating: "Q", count: 43)
    static let wrongQRCredential = "omb_pair_" + String(repeating: "z", count: 43)
    static let deviceName = "Ada's iPhone"
    static let serverName = "Ada's Mac"
}

// MARK: - BF-2591: The Native Server Speaks The iOS Pairing Contract

@Suite("Native companion server speaks the iOS pairing contract (BF-2591)")
struct NativeCompanionPairingContractTests {

    /// Two routes the app might advertise: hosted HTTPS first, then the
    /// tailnet.
    private static func advertisement() throws -> CompanionEndpointAdvertisement {
        let hosted = try #require(CompanionEndpoint(url: "https://mac.example.com", kind: .hosted, priority: 0))
        let tailnet = try #require(
            CompanionEndpoint(url: "http://ada-mac.tail0000.ts.net:8810", kind: .tailnet, priority: 100)
        )
        return CompanionEndpointAdvertisement(
            serverName: PairingFixture.serverName,
            hosts: ["ada-mac.tail0000.ts.net"],
            endpoints: [hosted, tailnet]
        )
    }

    /// The refusal a pairing attempt got through the real client, or `nil`
    /// when it paired (or failed some other way, which the caller's status
    /// check then reports).
    private static func pairRefusal(
        _ harness: ClientHarness,
        credential: String,
        pairRequestId: String? = nil
    ) async -> APIError? {
        do {
            _ = try await CompanionClient.pair(
                connection: harness.connection,
                credential: credential,
                deviceName: PairingFixture.deviceName,
                pairRequestId: pairRequestId,
                session: harness.session
            )
            return nil
        } catch {
            return error as? APIError
        }
    }

    @Test("GET /api/health carries the identity the phone checks before it pairs")
    func healthIdentityIsAcceptedByTheClient() async throws {
        let db = try DatabaseService(path: ":memory:")
        // No window is open, so the pairing POST is refused.  The client only
        // sends that POST after it accepts the health probe; a probe it
        // rejects ends in `PairingRouteError` instead.
        let server = NativeCompanionServer(database: db)
        let harness = ClientHarness(server: server)
        defer { harness.close() }

        let refusal = await #expect(throws: APIError.self) {
            _ = try await CompanionClient.pairFirstReachable(
                connection: harness.connection,
                credential: PairingFixture.code,
                deviceName: PairingFixture.deviceName,
                session: harness.session
            )
        }
        #expect(refusal?.statusCode == 401)

        struct HealthIdentity: Decodable {
            let app: String
            let ready: Bool?
        }
        let health = await server.handleRequest(CompanionHTTPRequest(method: "GET", path: "/api/health"))
        #expect(health.statusCode == 200)
        let identity = try health.decodeJSON(HealthIdentity.self)
        #expect(identity.app == NativeCompanionServer.healthAppIdentity)
        #expect(identity.ready == true)
    }

    @Test("The manual code pairs the real client, and the envelope decodes as PairResponse")
    func manualCodePairsThroughTheRealClient() async throws {
        let db = try DatabaseService(path: ":memory:")
        let advertisement = try Self.advertisement()
        let server = NativeCompanionServer(
            database: db,
            pairingCode: PairingFixture.code,
            endpointAdvertisement: advertisement
        )
        let harness = ClientHarness(server: server)
        defer { harness.close() }

        let outcome = try await CompanionClient.pairFirstReachable(
            connection: harness.connection,
            credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName,
            pairRequestId: UUID().uuidString,
            session: harness.session
        )
        let paired = outcome.response
        #expect(paired.token.hasPrefix("bf_tok_"))
        #expect(!paired.device.id.isEmpty)
        #expect(paired.device.name == PairingFixture.deviceName)
        #expect(paired.device.createdAt > 0)
        #expect(paired.device.lastSeenAt == paired.device.createdAt)
        #expect(paired.serverName == PairingFixture.serverName)
        #expect(paired.hosts == ["ada-mac.tail0000.ts.net"])
        #expect(paired.endpoints?.map(\.url) == advertisement.endpoints.map(\.url))

        // The minted token is a working device credential.
        let metadata = try await harness.client(token: paired.token).connectionMetadata()
        #expect(metadata.serverName == PairingFixture.serverName)
    }

    private static func insertMainBot(into db: DatabaseService) async throws {
        let rawBot = #"""
        {"id":"bot-a","threadId":"thread-a","name":"Ava","title":"Assistant","description":"",
        "notifications":false,"color":"#3366ff","unread":false,
        "modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1}
        """#
        try await db.upsertBot(StoredBotRecord(
            id: "bot-a", name: "Ava", threadId: "thread-a", createdAt: 1, rawJSON: rawBot
        ))
    }

    @Test("The paired phone hydrates the native fleet and pages exact in-thread message IDs")
    func pairedPhoneReadsNativeFleetAndHistory() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        try await db.upsertBot(StoredBotRecord(id: "invalid", name: "Invalid", createdAt: 2, rawJSON: "{}"))
        let typed = Room(
            id: "typed-room", threadId: "thread-typed", name: "Native Room", memberIds: ["bot-a"],
            defaultResponder: .init(kind: "mentions"), bulletin: "", unread: false, createdAt: 2_000
        )
        try await db.insertNativeRoom(typed)
        var duplicate = typed
        duplicate.threadId = "thread-shadow"
        duplicate.name = "Shadow"
        try await db.upsertRoom(.init(
            id: duplicate.id, name: duplicate.name, threadId: duplicate.threadId, createdAt: 1,
            rawJSON: String(decoding: try JSONEncoder().encode(duplicate), as: UTF8.self)
        ))
        let rawRoom = #"""
        {"id":"room-a","threadId":"thread-room","name":"Room","memberIds":["bot-a"],
        "defaultResponder":{"kind":"mentions"},"bulletin":"","unread":false,"createdAt":1}
        """#
        try await db.upsertRoom(StoredRoomRecord(
            id: "room-a", name: "Room", threadId: "thread-room", createdAt: 1, rawJSON: rawRoom
        ))
        for thread in [
            ThreadRecord(id: "thread-a", title: "Main", botId: "bot-a"),
            ThreadRecord(id: "thread-task", title: "Task", botId: "bot-a"),
            ThreadRecord(id: "thread-room", title: "Room"),
            ThreadRecord(id: "thread-orphan", title: "Orphan")
        ] {
            try await db.upsertThread(thread)
        }

        let rows: [(id: String, thread: String, role: String, time: Double)] = [
            ("msg-c", "thread-a", "assistant", 10),
            ("msg-a", "thread-a", "user", 10),
            ("msg-b", "thread-a", "assistant", 10),
            ("msg-d", "thread-a", "user", 11),
            ("room-msg", "thread-room", "user", 11),
            ("typed-msg", "thread-typed", "assistant", 11),
            ("orphan-msg", "thread-orphan", "user", 11)
        ]
        for row in rows {
            try await db.insertMessage(MessageRecord(
                id: row.id, threadId: row.thread, role: row.role, content: row.id, createdAt: row.time
            ))
        }
        let legacyBot = CompanionBotRecord(id: "legacy", name: "Legacy", title: "Fixture")
        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code, bots: [legacyBot])
        let harness = ClientHarness(server: server)
        defer { harness.close() }
        let paired = try await CompanionClient.pair(
            connection: harness.connection, credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName, session: harness.session
        )
        let client = harness.client(token: paired.token)
        let fleet = try await client.fleet(messages: 1)
        let bot = try #require(fleet.bots.first)
        #expect(fleet.bots.map(\.id) == ["bot-a"])
        #expect(bot.tasks?.map(\.threadId) == ["thread-task"])
        #expect(bot.messages?.map(\.id) == ["msg-d"])
        #expect(bot.messages?.first?.at == 11_000)
        #expect(bot.hasMore == true)
        #expect(fleet.usesChronologicalTranscript)
        #expect(fleet.groups.map(\.id) == ["room-a", "typed-room"])
        #expect(fleet.groups.last?.name == "Native Room")
        #expect(fleet.groups.last?.messages?.map(\.id) == ["typed-msg"])
        #expect(fleet.groups.first?.messages?.map(\.id) == ["room-msg"])
        #expect(fleet.groups.first?.hasMore == false)
        let zero = try await client.fleet(messages: 0)
        #expect(zero.bots.first?.messages == [])
        #expect(zero.bots.first?.hasMore == true)

        let latest = try await client.messages(threadId: "thread-a", limit: 2)
        #expect(latest.messages.map(\.id) == ["msg-c", "msg-d"])
        #expect(latest.messages.map(\.at) == [10_000, 11_000])
        #expect(latest.messages.map(\.role) == [.bot, .user])
        #expect(latest.hasMore == true)
        let before = try await client.messages(threadId: "thread-a", before: "msg-c", limit: 2)
        #expect(before.messages.map(\.id) == ["msg-a", "msg-b"])
        #expect(before.hasMore == false)
        let around = try await client.messages(threadId: "thread-a", around: "msg-d", limit: 3)
        #expect(around.messages.map(\.id) == ["msg-b", "msg-c", "msg-d"])
        #expect(around.hasMore == true)
        let firstWindow = try await client.messages(threadId: "thread-a", around: "msg-a", limit: 2)
        #expect(firstWindow.messages.map(\.id) == ["msg-a", "msg-b"])
        #expect(firstWindow.hasMore == false) // Newer rows do not affect the backwards cursor.
        let middleWindow = try await client.messages(threadId: "thread-a", around: "msg-b", limit: 2)
        #expect(middleWindow.messages.map(\.id) == ["msg-b", "msg-c"])
        #expect(middleWindow.hasMore == true)
        let roomPage = try await client.messages(threadId: "thread-room")
        #expect(roomPage.messages.map(\.id) == ["room-msg"])
        let typedPage = try await client.messages(threadId: "thread-typed", around: "typed-msg")
        #expect(typedPage.messages.map(\.id) == ["typed-msg"])
        #expect(typedPage.messages.first?.role == .bot)
        let taskPage = try await client.messages(threadId: "thread-task")
        #expect(taskPage.messages.isEmpty)
        #expect(taskPage.hasMore == false)

        let headers = ["Authorization": "Bearer \(paired.token)"]
        let legacy = await server.handleRequest(.init(method: "GET", path: "/api/bots", headers: headers))
        #expect(try JSONDecoder().decode([CompanionBotRecord].self, from: legacy.body) == [legacyBot])
        for route in ["/api/threads/thread-a", "/api/threads/thread-a/messages"] {
            let thread = await server.handleRequest(.init(method: "GET", path: route, headers: headers))
            let body = try #require(JSONSerialization.jsonObject(with: thread.body) as? [String: Any])
            #expect(body["id"] as? String == "thread-a")
            #expect(body["hasMore"] == nil)
            let messages = try #require(body["messages"] as? [[String: Any]])
            #expect(messages.count == 4)
            #expect(messages.contains { $0["content"] as? String == "msg-a" && $0["createdAt"] as? Double == 10 })
        }
        for query in [
            "/api/threads/thread-a/messages?before=room-msg",
            "/api/threads/thread-a/messages?around=missing",
            "/api/threads/thread-missing/messages?limit=1",
            "/api/threads/thread-orphan/messages?limit=1"
        ] {
            let response = await server.handleRequest(.init(method: "GET", path: query, headers: headers))
            #expect(response.statusCode == 404)
        }
        // The old write/read DTO still works for a standalone thread. Only
        // the phone's paged route requires a persisted bot or room owner.
        let legacyPath = "/api/threads/legacy-standalone"
        let legacyPost = await server.handleRequest(.init(
            method: "POST", path: legacyPath + "/messages", headers: headers,
            jsonString: #"{"id":"legacy-message","content":"Standalone fixture"}"#
        ))
        #expect(legacyPost.statusCode == 201)
        for route in [legacyPath, legacyPath + "/messages"] {
            let response = await server.handleRequest(.init(method: "GET", path: route, headers: headers))
            #expect(response.statusCode == 200)
            let body = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
            let messages = try #require(body["messages"] as? [[String: Any]])
            #expect(messages.first?["id"] as? String == "legacy-message")
            #expect(messages.first?["content"] as? String == "Standalone fixture")
        }
        let standalonePage = await #expect(throws: APIError.self) {
            _ = try await client.messages(threadId: "legacy-standalone", limit: 1)
        }
        #expect(standalonePage?.statusCode == 404)

        let zeroPage = try await client.messages(threadId: "thread-a", limit: 0)
        #expect(zeroPage.messages.isEmpty)
        #expect(zeroPage.hasMore == true)
        let zeroBefore = try await client.messages(threadId: "thread-a", before: "msg-c", limit: 0)
        #expect(zeroBefore.messages.isEmpty && zeroBefore.hasMore == true)
        let zeroAround = try await client.messages(threadId: "thread-a", around: "msg-c", limit: 0)
        #expect(zeroAround.messages.map(\.id) == ["msg-c"])
        #expect(zeroAround.hasMore == true)
        let maxPage = try await client.messages(threadId: "thread-a", limit: 200)
        #expect(maxPage.messages.map(\.id) == ["msg-a", "msg-b", "msg-c", "msg-d"])
        #expect(maxPage.hasMore == false)

        let path = "/api/threads/thread-a/messages"
        let emptyCursor = await server.handleRequest(.init(
            method: "GET", path: path, queryItems: ["before": ""], headers: headers
        ))
        #expect(emptyCursor.statusCode == 200)
        #expect(try JSONDecoder().decode(ThreadPage.self, from: emptyCursor.body).messages.map(\.id) ==
                ["msg-a", "msg-b", "msg-c", "msg-d"])

        let largestCursor = String(repeating: "a", count: CompanionFieldLimits.messageId)
        let unknownCursor = await server.handleRequest(.init(
            method: "GET", path: path, queryItems: ["before": largestCursor], headers: headers
        ))
        #expect(unknownCursor.statusCode == 404)

        for badQuery in [
            ["limit": "201"], ["limit": "0000"], ["limit": "-1"],
            ["before": largestCursor + "a"], ["around": String(repeating: "é", count: 65)],
            ["before": "msg-c\u{0000}extra"], ["before": "msg-a", "around": "msg-c"],
        ] {
            let response = await server.handleRequest(.init(
                method: "GET", path: path, queryItems: badQuery, headers: headers
            ))
            #expect(response.statusCode == 400)
        }

        let forged = await #expect(throws: APIError.self) {
            _ = try await harness.client(token: UUID().uuidString).fleet(messages: 1)
        }
        #expect(forged?.isUnauthorized == true)
        let revoked = await server.revokeDevice(id: paired.device.id)
        #expect(revoked)
        let afterRevoke = await #expect(throws: APIError.self) {
            _ = try await client.messages(threadId: "thread-a")
        }
        #expect(afterRevoke?.isUnauthorized == true)
    }

    @Test("A phone reads bounded native history through an ephemeral loopback listener")
    func pairedPhoneReadsHistoryOverLoopback() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(ThreadRecord(id: "thread-a", title: "Main", botId: "bot-a"))
        for index in 0..<204 {
            try await db.insertMessage(MessageRecord(
                id: "message-\(index)", threadId: "thread-a", role: "assistant",
                content: "Fixture response", createdAt: Double(index)
            ))
        }
        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let port = try #require(try await server.startListening(port: 0))
        do {
            let connection = Connection(name: "Loopback Fixture", host: "127.0.0.1", port: Int(port))
            let paired = try await CompanionClient.pair(
                connection: connection, credential: PairingFixture.code,
                deviceName: PairingFixture.deviceName, session: session
            )
            let client = CompanionClient(connection: connection, token: paired.token, session: session)
            let fleet = try await client.fleet(messages: 201)
            #expect(fleet.bots.first?.messages?.count == 200)
            #expect(fleet.bots.first?.messages?.last?.id == "message-203")
            #expect(fleet.bots.first?.hasMore == true)
            let page = try await client.messages(threadId: "thread-a", around: "message-102", limit: 200)
            #expect(page.messages.count == 200)
            #expect(page.messages.contains { $0.id == "message-102" })
            #expect(page.messages.first?.at == 3_000)
            #expect(page.hasMore == true)
        } catch {
            await server.stopListening()
            throw error
        }
        await server.stopListening()
        #expect(await server.listeningPort == nil)
    }

    @Test("A pinned foreground Stop refuses overlapping and replacement paired ownership")
    func stopTargetDoesNotFallThroughToAnotherOwner() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(ThreadRecord(id: "thread-a", title: "Main", botId: "bot-a"))
        let driver = PairedTurnFixture(database: db)
        let foreground = NativeForegroundChatActivity()
        let destination = NativeCompanionChat.Destination.bot(id: "bot-a", threadId: "thread-a")
        let foregroundGeneration = UUID()
        foreground.begin(destination, generation: foregroundGeneration) {
            Issue.record("An ambiguous or stale Stop reached the foreground owner")
            return true
        }
        let broker = NativeCompanionChat(database: db, foreground: foreground, stop: { threadId, messageId in
            await driver.stop(threadId: threadId, messageId: messageId)
        }, send: { _, threadId, text, messageId in
            try await driver.start(threadId: threadId, roomId: nil, text: text, messageId: messageId)
        })
        let pinned = try #require(await broker.stopTarget(for: destination))
        #expect(pinned == .foreground(foregroundGeneration))

        let receipt = try await broker.submit(destination, text: "Fixture", requestID: "overlap", deviceID: "fixture-device")
        #expect(await broker.stopTarget(for: destination) == nil)
        #expect(await !broker.interrupt(destination, target: pinned))
        #expect(await driver.stopped.isEmpty)

        foreground.finish(destination, generation: foregroundGeneration, ending: .completed)
        #expect(await !broker.interrupt(destination, target: pinned))
        let replacement = try #require(await broker.stopTarget(for: destination))
        #expect(await broker.interrupt(destination, target: replacement))
        #expect(await driver.stopped.map(\.messageId) == [receipt.messageId])
    }

    @Test("Authorized native Send and exact Stop publish sequenced phone frames and close access on revoke")
    func pairedNativeSendStopAndReplay() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(ThreadRecord(id: "thread-a", title: "Main", botId: "bot-a"))
        try await db.upsertThread(ThreadRecord(id: "thread-detached", title: "Detached", botId: "bot-a"))
        let room = Room(
            id: "room-native", threadId: "thread-room", name: "Native Room", memberIds: ["bot-a"],
            defaultResponder: .init(kind: "mentions"), bulletin: "", unread: false, createdAt: 2_000
        )
        try await db.insertNativeRoom(room)
        let driver = PairedTurnFixture(database: db)
        let broker = NativeCompanionChat(database: db, roomTurns: .init(send: { roomId, threadId, text, messageId in
            try await driver.start(threadId: threadId, roomId: roomId, text: text, messageId: messageId)
        }, stop: { _, threadId, messageId in
            await driver.stop(threadId: threadId, messageId: messageId)
        }), stop: { threadId, messageId in
            await driver.stop(threadId: threadId, messageId: messageId)
        }, send: { _, threadId, text, messageId in
            try await driver.start(threadId: threadId, roomId: nil, text: text, messageId: messageId)
        })
        let server = await NativeCompanionServer.withPairedChat(database: db, pairingCode: PairingFixture.code, nativeChat: broker)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let port = try #require(try await server.startListening(port: 0))
        do {
            let connection = Connection(name: "Loopback Fixture", host: "127.0.0.1", port: Int(port))
            let paired = try await CompanionClient.pair(
                connection: connection, credential: PairingFixture.code,
                deviceName: PairingFixture.deviceName, session: session
            )
            let client = CompanionClient(connection: connection, token: paired.token, session: session)
            let unauthorized = CompanionClient(connection: connection, token: nil, session: session)
            let denied = await #expect(throws: APIError.self) {
                _ = try await unauthorized.send(
                    text: "Fixture prompt", toBot: "bot-a", threadId: "thread-a", idempotencyKey: "unauthorized"
                )
            }
            #expect(denied?.statusCode == 401)
            #expect(await driver.started.isEmpty)

            let cold = try await Self.readSocketFrames(client: client, since: nil, count: 1)
            guard case .hello(let cursor, false) = cold[0].frame else { throw SocketFixtureError.unexpectedFrame }
            let first = try await Self.postChatFixture(
                session, port: port, token: paired.token, path: "/api/bots/bot-a/messages",
                body: #"{"threadId":"thread-a","text":"Fixture prompt","idempotencyKey":"bot-request"}"#
            )
            #expect(first.status == 202)
            let receipt = try JSONDecoder().decode(PairedChatReceipt.self, from: first.data)
            #expect(receipt.threadId == "thread-a")
            #expect(try await db.loadMessage(id: receipt.messageId)?.content == "Fixture prompt")

            let frames = try await Self.readSocketFrames(client: client, since: cursor, count: 6)
            guard case .hello(_, true) = frames[0].frame,
                  case .bot(let busy) = frames[1].frame,
                  case .message(let promptThread, let prompt) = frames[2].frame,
                  case .runtime(let answer) = frames[3].frame,
                  case .runtime(let reasoning) = frames[4].frame,
                  case .message(let replyThread, let reply) = frames[5].frame else {
                throw SocketFixtureError.unexpectedFrame
            }
            #expect(busy.busy == true && busy.messages == nil)
            #expect(promptThread == "thread-a" && prompt.id == receipt.messageId)
            #expect(answer.delta == "Fixture answer. " && answer.streamKind == "assistant_text")
            #expect(reasoning.delta == "Fixture reasoning." && reasoning.streamKind == "reasoning_text")
            #expect(replyThread == "thread-a" && reply.text?.contains("«redacted") == true)
            #expect(reply.text?.contains(PairedTurnFixture.syntheticValue) == false)
            let sequence = frames.dropFirst().compactMap(\.seq)
            #expect(sequence.count == 5 && sequence == sequence.sorted() && Set(sequence).count == 5)
            #expect(try await client.fleet(messages: 0).bots.first?.busy == true)

            let replay = try await Self.postChatFixture(
                session, port: port, token: paired.token, path: "/api/bots/bot-a/messages",
                body: #"{"threadId":"thread-a","text":"Fixture prompt","idempotencyKey":"bot-request"}"#
            )
            #expect(replay.status == 202)
            #expect(try JSONDecoder().decode(PairedChatReceipt.self, from: replay.data) == receipt)
            let otherThread = await #expect(throws: APIError.self) {
                try await client.send(
                    text: "Fixture prompt", toRoom: room.id, threadId: room.threadId, idempotencyKey: "bot-request"
                )
            }
            #expect(otherThread?.statusCode == 409)
            let otherPayload = await #expect(throws: APIError.self) {
                _ = try await client.send(
                    text: "Other content", toBot: "bot-a", threadId: "thread-a", idempotencyKey: "bot-request"
                )
            }
            #expect(otherPayload?.statusCode == 409)
            #expect(await driver.started.count == 1)

            let wrongStop = await #expect(throws: APIError.self) {
                try await client.interrupt(botId: "bot-a", threadId: "thread-detached")
            }
            #expect(wrongStop?.statusCode == 409)
            #expect(await driver.stopped.isEmpty)

            let lastReplySeq = try #require(frames.last?.seq)
            let replayCursor = try #require(cursor.split(separator: ":").first) + ":\(lastReplySeq)"
            try await client.interrupt(botId: "bot-a", threadId: "thread-a")
            let stoppedFrames = try await Self.readSocketFrames(client: client, since: String(replayCursor), count: 3)
            guard case .runtime(let ended) = stoppedFrames[1].frame, case .bot(let idle) = stoppedFrames[2].frame else {
                throw SocketFixtureError.unexpectedFrame
            }
            #expect(ended.type == "turn.aborted" && ended.threadId == "thread-a" && idle.busy == false)
            #expect(await driver.stopped == [.init(threadId: "thread-a", roomId: nil, messageId: receipt.messageId)])
            let settledReplay = try await Self.postChatFixture(
                session, port: port, token: paired.token, path: "/api/bots/bot-a/messages",
                body: #"{"threadId":"thread-a","text":"Fixture prompt","idempotencyKey":"bot-request"}"#
            )
            #expect(settledReplay.status == 202)
            #expect(try JSONDecoder().decode(PairedChatReceipt.self, from: settledReplay.data) == receipt)
            #expect(await driver.started.count == 1)

            _ = try await client.send(
                text: "Detached fixture", toBot: "bot-a", otherThread: "thread-detached", idempotencyKey: "detached-request"
            )
            try await client.send(
                text: "Room fixture", toRoom: room.id, threadId: room.threadId, idempotencyKey: "room-request"
            )
            #expect(await driver.started.map(\.threadId) == ["thread-a", "thread-detached", room.threadId])
            #expect(await driver.started.last?.roomId == room.id)
            #expect(try await client.fleet(messages: 0).groups.first?.isWorking == true)
            try await client.interrupt(groupId: room.id, threadId: room.threadId)
            #expect(await driver.stopped.last?.threadId == room.threadId)
            let stillRunning = await broker.generation(for: .bot(id: "bot-a", threadId: "thread-detached"))
            #expect(stillRunning != nil)
            try await client.interrupt(botId: "bot-a", threadId: "thread-detached")

            #expect(await server.revokeDevice(id: paired.device.id))
            let revoked = await #expect(throws: APIError.self) {
                _ = try await client.send(
                    text: "After revoke", toBot: "bot-a", threadId: "thread-a", idempotencyKey: "revoked"
                )
            }
            #expect(revoked?.statusCode == 401)
            let revokedStop = await #expect(throws: APIError.self) {
                try await client.interrupt(botId: "bot-a", threadId: "thread-a")
            }
            #expect(revokedStop?.statusCode == 401)
            #expect(await driver.started.count == 3)
        } catch {
            await driver.finish()
            await server.stopListening()
            throw error
        }
        await driver.finish()
        await server.stopListening()
    }

    @Test("Native chat validates typed bodies and rolls back failed admission without changing the default server")
    func pairedNativeChatValidatesAndRollsBack() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(ThreadRecord(id: "thread-a", title: "Main", botId: "bot-a"))
        let rawRoom = Room(
            id: "legacy-room", threadId: "thread-legacy", name: "Legacy", memberIds: ["bot-a"],
            defaultResponder: .init(kind: "mentions"), bulletin: "", unread: false, createdAt: 1
        )
        try await db.upsertRoom(.init(
            id: rawRoom.id, name: rawRoom.name, threadId: rawRoom.threadId, createdAt: 1,
            rawJSON: String(decoding: try JSONEncoder().encode(rawRoom), as: UTF8.self)
        ))
        try await db.upsertThread(.init(id: rawRoom.threadId, title: rawRoom.name))
        let driver = PairedTurnFixture(database: db)
        let broker = NativeCompanionChat(database: db, stop: { threadId, messageId in
            await driver.stop(threadId: threadId, messageId: messageId)
        }, send: { _, threadId, text, messageId in
            try await driver.start(threadId: threadId, roomId: nil, text: text, messageId: messageId)
        })
        let server = await NativeCompanionServer.withPairedChat(database: db, pairingCode: PairingFixture.code, nativeChat: broker)
        let harness = ClientHarness(server: server)
        defer { harness.close() }
        let pairing = try await CompanionClient.pair(
            connection: harness.connection, credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName, session: harness.session
        )
        let headers = ["Authorization": "Bearer \(pairing.token)"]
        let send = "/api/bots/bot-a/messages"
        for body in [
            "[]", #"{"text":"hello","idempotencyKey":"fixture"}"#,
            #"{"threadId":null,"text":"hello","idempotencyKey":"fixture"}"#,
            #"{"threadId":"thread-a","text":3,"idempotencyKey":"fixture"}"#,
            #"{"threadId":"thread-a","text":"hello","idempotencyKey":"bad key"}"#,
            #"{"threadId":"thread-a","text":"hello","idempotencyKey":"fixture","busyDelivery":"queue"}"#,
            #"{"threadId":"thread-a","text":"hello","idempotencyKey":"fixture","recording":null}"#
        ] {
            let response = await server.handleRequest(.init(method: "POST", path: send, headers: headers, jsonString: body))
            #expect(response.statusCode == 400)
        }
        let mismatch = await server.handleRequest(.init(
            method: "POST", path: send, headers: headers,
            jsonString: #"{"threadId":"thread-other","text":"hello","idempotencyKey":"fixture"}"#
        ))
        #expect(mismatch.statusCode == 409)
        let legacyRoom = await server.handleRequest(.init(
            method: "POST", path: "/api/groups/legacy-room/messages", headers: headers,
            jsonString: #"{"threadId":"thread-legacy","text":"hello","idempotencyKey":"legacy-room"}"#
        ))
        #expect(legacyRoom.statusCode == 404)
        for route in ["/api/threads/thread-a/messages", "/api/threads/thread-a/interrupt"] {
            let response = await server.handleRequest(.init(method: "POST", path: route, headers: headers))
            #expect(response.statusCode == 403)
        }
        #expect(await driver.started.isEmpty)

        await driver.failNext()
        let body = #"{"threadId":"thread-a","text":"Retry fixture","idempotencyKey":"admission"}"#
        let failed = await server.handleRequest(.init(method: "POST", path: send, headers: headers, jsonString: body))
        #expect(failed.statusCode == 503)
        #expect(await broker.generation(for: .bot(id: "bot-a", threadId: "thread-a")) == nil)
        #expect(try await db.loadRecentMessages(forThread: "thread-a").messages.isEmpty)
        let retried = await server.handleRequest(.init(method: "POST", path: send, headers: headers, jsonString: body))
        #expect(retried.statusCode == 202)
        #expect(await driver.attempts == 2)
        #expect(await driver.started.count == 1)
        await driver.finish()

        let defaultServer = NativeCompanionServer(database: db, pairedTokens: [pairing.token])
        let stillDormant = await defaultServer.handleRequest(.init(method: "POST", path: send, headers: headers, jsonString: body))
        #expect(stillDormant.statusCode == 404)
        let legacyStop = await defaultServer.handleRequest(.init(
            method: "POST", path: "/api/threads/thread-a/interrupt", headers: headers
        ))
        #expect(legacyStop.statusCode == 200)
    }

    private struct PairedChatReceipt: Decodable, Equatable {
        var threadId: String
        var messageId: String
    }

    private static func postChatFixture(
        _ session: URLSession, port: UInt16, token: String, path: String, body: String
    ) async throws -> (status: Int, data: Data) {
        let url = try #require(URL(string: "http://127.0.0.1:\(port)\(path)"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data(body.utf8)
        let (data, response) = try await session.data(for: request)
        return (try #require((response as? HTTPURLResponse)?.statusCode), data)
    }

    private actor PairedTurnFixture {
        static let syntheticValue = "sk_" + "live_" + String(repeating: "0", count: 14)
        struct Start: Equatable {
            let threadId: String
            let roomId: String?
            let messageId: String
        }
        private enum Failure: Error { case fixtureAdmission }
        let database: DatabaseService
        private(set) var attempts = 0
        private(set) var started: [Start] = []
        private(set) var stopped: [Start] = []
        private var active: [String: (Start, AsyncStream<Frame>.Continuation)] = [:]
        private var nextFails = false

        init(database: DatabaseService) { self.database = database }
        func failNext() { nextFails = true }

        func start(threadId: String, roomId: String?, text: String, messageId: String) async throws -> AsyncStream<Frame> {
            attempts += 1
            if nextFails {
                nextFails = false
                throw Failure.fixtureAdmission
            }
            try await database.insertMessage(.init(
                id: messageId, threadId: threadId, role: "user", content: text, createdAt: 13
            ))
            let (stream, continuation) = AsyncStream<Frame>.makeStream()
            let start = Start(threadId: threadId, roomId: roomId, messageId: messageId)
            started.append(start)
            active[threadId] = (start, continuation)
            if threadId == "thread-a" && text == "Fixture prompt" {
                continuation.yield(.runtime(.init(
                    type: "content.delta", threadId: threadId, delta: "Fixture answer. ", streamKind: "assistant_text"
                )))
                continuation.yield(.runtime(.init(
                    type: "content.delta", threadId: threadId, delta: "Fixture reasoning.", streamKind: "reasoning_text"
                )))
                var reply = Message(id: "assistant-fixture", role: .bot, kind: .text, at: 14_000)
                reply.text = Self.syntheticValue
                continuation.yield(.message(threadId: threadId, message: reply))
            }
            return stream
        }

        func stop(threadId: String, messageId: String) {
            guard let (turn, continuation) = active[threadId], turn.messageId == messageId else { return }
            active.removeValue(forKey: threadId)
            stopped.append(turn)
            continuation.finish()
        }

        func finish() {
            for (_, continuation) in active.values { continuation.finish() }
            active.removeAll()
        }
    }

    private enum SocketFixtureError: Error {
        case missingFrames
        case timeout
        case unexpectedFrame
    }

    private static func readSocketFrames(
        client: CompanionClient, since: String?, count: Int
    ) async throws -> [StreamFrame] {
        try await withThrowingTaskGroup(of: [StreamFrame].self) { group in
            group.addTask {
                var frames: [StreamFrame] = []
                for try await frame in try client.events(since: since) {
                    frames.append(frame)
                    if frames.count == count { return frames }
                }
                throw SocketFixtureError.missingFrames
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw SocketFixtureError.timeout
            }
            defer { group.cancelAll() }
            guard let frames = try await group.next() else { throw SocketFixtureError.missingFrames }
            return frames
        }
    }

    @Test("The QR credential pairs the real client and spends the manual code with it")
    func qrCredentialPairsThroughTheRealClient() async throws {
        let db = try DatabaseService(path: ":memory:")
        let qrCredential = NativeCompanionServer.makePairingQRCredential()
        // The minted credential is one the phone's own invite parser accepts.
        let inviteURL = try #require(
            URL(string: "botfleet-ios://pair?address=ada-mac.tail0000.ts.net:8810&token=\(qrCredential)")
        )
        #expect(PairingInvite.parse(inviteURL)?.credential == qrCredential)

        let server = NativeCompanionServer(database: db)
        await server.openPairingWindow(code: PairingFixture.code, qrCredential: qrCredential)
        let harness = ClientHarness(server: server)
        defer { harness.close() }

        let outcome = try await CompanionClient.pairFirstReachable(
            connection: harness.connection,
            credential: qrCredential,
            deviceName: PairingFixture.deviceName,
            session: harness.session
        )
        #expect(outcome.response.token.hasPrefix("bf_tok_"))
        // With nothing advertised, hosts and endpoints are absent, not empty.
        #expect(outcome.response.serverName.isEmpty)
        #expect(outcome.response.hosts == nil)
        #expect(outcome.response.endpoints == nil)

        // One window, one device: the code still on screen no longer redeems.
        let second = await Self.pairRefusal(harness, credential: PairingFixture.code)
        #expect(second?.statusCode == 401)
    }

    @Test("Wrong guesses at the code and the QR credential spend one shared budget")
    func wrongGuessesShareOneBudget() async throws {
        let db = try DatabaseService(path: ":memory:")

        // Four wrong guesses, two of each variant, leave the window open.
        let survives = NativeCompanionServer(
            database: db,
            pairingCode: PairingFixture.code,
            pairingQRCredential: PairingFixture.qrCredential
        )
        let survivesHarness = ClientHarness(server: survives)
        defer { survivesHarness.close() }
        for guess in [
            PairingFixture.wrongCode, PairingFixture.wrongQRCredential,
            PairingFixture.wrongCode, PairingFixture.wrongQRCredential,
        ] {
            let refusal = await Self.pairRefusal(survivesHarness, credential: guess)
            #expect(refusal?.statusCode == 403)
        }
        let paired = try await CompanionClient.pair(
            connection: survivesHarness.connection,
            credential: PairingFixture.qrCredential,
            deviceName: PairingFixture.deviceName,
            session: survivesHarness.session
        )
        #expect(paired.token.hasPrefix("bf_tok_"))

        // A fifth wrong guess, whichever variant, burns the window for both.
        let burns = NativeCompanionServer(
            database: db,
            pairingCode: PairingFixture.code,
            pairingQRCredential: PairingFixture.qrCredential
        )
        let burnsHarness = ClientHarness(server: burns)
        defer { burnsHarness.close() }
        var statuses: [Int?] = []
        for guess in [
            PairingFixture.wrongQRCredential, PairingFixture.wrongCode,
            PairingFixture.wrongQRCredential, PairingFixture.wrongCode,
            PairingFixture.wrongQRCredential,
        ] {
            let refusal = await Self.pairRefusal(burnsHarness, credential: guess)
            statuses.append(refusal?.statusCode)
        }
        #expect(statuses == [403, 403, 403, 403, 429])
        #expect(await Self.pairRefusal(burnsHarness, credential: PairingFixture.code)?.statusCode == 401)
        #expect(await Self.pairRefusal(burnsHarness, credential: PairingFixture.qrCredential)?.statusCode == 401)
    }

    @Test("The window expires for both variants at its TTL")
    func windowExpiresForBothVariants() async throws {
        let db = try DatabaseService(path: ":memory:")
        let time = ManualClock()
        let server = NativeCompanionServer(
            database: db,
            pairingCode: PairingFixture.code,
            pairingQRCredential: PairingFixture.qrCredential,
            clock: { time.now() }
        )
        let harness = ClientHarness(server: server)
        defer { harness.close() }

        // A second before the TTL the window is open: a wrong guess is wrong,
        // not expired.
        time.advance(by: NativeCompanionServer.pairingWindowTTL - 1)
        #expect(await Self.pairRefusal(harness, credential: PairingFixture.wrongCode)?.statusCode == 403)

        time.advance(by: 1)
        let expired = await Self.pairRefusal(harness, credential: PairingFixture.qrCredential)
        #expect(expired?.statusCode == 401)
        #expect(expired?.errorDescription == "pairing_code_expired")
        #expect(await Self.pairRefusal(harness, credential: PairingFixture.code)?.statusCode == 401)
    }

    @Test("A repeated pairRequestId with the same credential recovers the same token")
    func pairRequestIdRecoversALostReply() async throws {
        let db = try DatabaseService(path: ":memory:")
        let time = ManualClock()
        let server = NativeCompanionServer(
            database: db,
            pairingCode: PairingFixture.code,
            pairingQRCredential: PairingFixture.qrCredential,
            clock: { time.now() }
        )
        let harness = ClientHarness(server: server)
        defer { harness.close() }
        let requestId = UUID().uuidString

        let first = try await CompanionClient.pair(
            connection: harness.connection,
            credential: PairingFixture.qrCredential,
            deviceName: PairingFixture.deviceName,
            pairRequestId: requestId,
            session: harness.session
        )

        // The reply was lost, and the phone repeats the same logical request.
        time.advance(by: 30)
        let recovered = try await CompanionClient.pair(
            connection: harness.connection,
            credential: PairingFixture.qrCredential,
            deviceName: PairingFixture.deviceName,
            pairRequestId: requestId,
            session: harness.session
        )
        #expect(recovered.token == first.token)
        #expect(recovered.device.id == first.device.id)

        // A different credential under the known id gets no token, even the
        // window's other credential.
        let wrongUnderKnownId = await Self.pairRefusal(
            harness,
            credential: PairingFixture.wrongQRCredential,
            pairRequestId: requestId
        )
        #expect(wrongUnderKnownId?.statusCode == 401)
        let codeUnderKnownId = await Self.pairRefusal(harness, credential: PairingFixture.code, pairRequestId: requestId)
        #expect(codeUnderKnownId?.statusCode == 401)
        // The same credential under a new id is a second redemption of a
        // spent window.
        let sameCredentialNewId = await Self.pairRefusal(
            harness,
            credential: PairingFixture.qrCredential,
            pairRequestId: UUID().uuidString
        )
        #expect(sameCredentialNewId?.statusCode == 401)

        // None of those refusals spent the replay.
        let again = try await CompanionClient.pair(
            connection: harness.connection,
            credential: PairingFixture.qrCredential,
            deviceName: PairingFixture.deviceName,
            pairRequestId: requestId,
            session: harness.session
        )
        #expect(again.token == first.token)
    }

    @Test("pairRequestId recovery ends at the window's original expiry, not a TTL after redemption")
    func pairRequestIdRecoveryEndsAtTheOriginalExpiry() async throws {
        let db = try DatabaseService(path: ":memory:")
        let time = ManualClock()
        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code, clock: { time.now() })
        let harness = ClientHarness(server: server)
        defer { harness.close() }
        let requestId = UUID().uuidString

        // Redeemed with the manual code 100 seconds into a 120-second window.
        time.advance(by: 100)
        let first = try await CompanionClient.pair(
            connection: harness.connection,
            credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName,
            pairRequestId: requestId,
            session: harness.session
        )

        time.advance(by: 19)
        let recovered = try await CompanionClient.pair(
            connection: harness.connection,
            credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName,
            pairRequestId: requestId,
            session: harness.session
        )
        #expect(recovered.token == first.token)

        // Twenty seconds after redemption the window's original expiry has
        // passed, and the token is not handed out again.
        time.advance(by: 1)
        let refused = await Self.pairRefusal(harness, credential: PairingFixture.code, pairRequestId: requestId)
        #expect(refused?.statusCode == 401)
    }

    @Test("Closing or reopening the window forgets the replay")
    func closingOrReopeningTheWindowForgetsTheReplay() async throws {
        let db = try DatabaseService(path: ":memory:")
        let requestId = UUID().uuidString

        let closed = NativeCompanionServer(database: db, pairingCode: PairingFixture.code)
        let closedHarness = ClientHarness(server: closed)
        defer { closedHarness.close() }
        _ = try await CompanionClient.pair(
            connection: closedHarness.connection,
            credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName,
            pairRequestId: requestId,
            session: closedHarness.session
        )
        await closed.closePairingWindow()
        let afterClose = await Self.pairRefusal(closedHarness, credential: PairingFixture.code, pairRequestId: requestId)
        #expect(afterClose?.statusCode == 401)

        // A new window has its own credentials, so the old request is just a
        // wrong guess against it.
        let reopened = NativeCompanionServer(database: db, pairingCode: PairingFixture.code)
        let reopenedHarness = ClientHarness(server: reopened)
        defer { reopenedHarness.close() }
        _ = try await CompanionClient.pair(
            connection: reopenedHarness.connection,
            credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName,
            pairRequestId: requestId,
            session: reopenedHarness.session
        )
        await reopened.openPairingWindow(code: "111111")
        let afterReopen = await Self.pairRefusal(reopenedHarness, credential: PairingFixture.code, pairRequestId: requestId)
        #expect(afterReopen?.statusCode == 403)
    }

    @Test("GET /api/companion/endpoints needs a paired token and answers from the injected advertisement")
    func endpointsRequireAuthentication() async throws {
        let db = try DatabaseService(path: ":memory:")
        let token = "bf_tok_endpoints_test"
        let advertisement = try Self.advertisement()
        let server = NativeCompanionServer(database: db, pairedTokens: [token], endpointAdvertisement: advertisement)
        let harness = ClientHarness(server: server)
        defer { harness.close() }

        let unauthenticated = await #expect(throws: APIError.self) {
            _ = try await harness.client(token: nil).connectionMetadata()
        }
        #expect(unauthenticated?.isUnauthorized == true)
        let unpaired = await #expect(throws: APIError.self) {
            _ = try await harness.client(token: UUID().uuidString).connectionMetadata()
        }
        #expect(unpaired?.isUnauthorized == true)

        let metadata = try await harness.client(token: token).connectionMetadata()
        #expect(metadata.serverName == PairingFixture.serverName)
        #expect(metadata.endpoints.map(\.url) == advertisement.endpoints.map(\.url))
        #expect(metadata.endpoints.map(\.kind) == [.hosted, .tailnet])
        // Like the Node sidecar's snapshot, this answer carries no legacy hosts.
        #expect(metadata.hosts == nil)

        // The app can change what is advertised while the server runs.
        let studio = try #require(CompanionEndpoint(url: "https://studio.example.com", kind: .hosted, priority: 0))
        await server.setEndpointAdvertisement(
            CompanionEndpointAdvertisement(serverName: "Studio Mac", endpoints: [studio])
        )
        let refreshed = try await harness.client(token: token).connectionMetadata()
        #expect(refreshed.serverName == "Studio Mac")
        #expect(refreshed.endpoints.map(\.url) == ["https://studio.example.com"])
    }

    @Test("Endpoints and the pairing response ignore a forged Host or X-Forwarded-Host")
    func endpointsIgnoreForgedForwardingHeaders() async throws {
        let db = try DatabaseService(path: ":memory:")
        let token = "bf_tok_forwarding_test"
        let advertisement = try Self.advertisement()
        let server = NativeCompanionServer(
            database: db,
            pairedTokens: [token],
            pairingCode: PairingFixture.code,
            endpointAdvertisement: advertisement
        )
        let forged = [
            "Host": "attacker.example",
            "X-Forwarded-Host": "attacker.example",
            "X-Forwarded-Proto": "https",
            "X-Forwarded-Port": "443",
            "Forwarded": "host=attacker.example;proto=https",
        ]
        let harness = ClientHarness(server: server, extraHeaders: forged)
        defer { harness.close() }

        let metadata = try await harness.client(token: token).connectionMetadata()
        #expect(metadata.serverName == PairingFixture.serverName)
        #expect(metadata.endpoints.map(\.url) == advertisement.endpoints.map(\.url))
        let advertisesForgedHost = metadata.endpoints.contains(where: { $0.url.contains("attacker") })
        #expect(!advertisesForgedHost)

        let paired = try await CompanionClient.pair(
            connection: harness.connection,
            credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName,
            session: harness.session
        )
        #expect(paired.endpoints?.map(\.url) == advertisement.endpoints.map(\.url))
        #expect(paired.hosts == ["ada-mac.tail0000.ts.net"])
    }

    @Test("With nothing injected, endpoints advertise nothing and the phone keeps its last routes")
    func endpointsDefaultAdvertisesNothing() async throws {
        let db = try DatabaseService(path: ":memory:")
        let token = "bf_tok_default_test"
        let server = NativeCompanionServer(database: db, pairedTokens: [token])

        struct EndpointSnapshot: Decodable {
            let serverName: String
            let endpoints: [CompanionEndpoint]
        }
        let raw = await server.handleRequest(
            CompanionHTTPRequest(
                method: "GET",
                path: "/api/companion/endpoints",
                headers: ["Authorization": "Bearer \(token)", "X-Forwarded-Host": "attacker.example"]
            )
        )
        #expect(raw.statusCode == 200)
        #expect(!raw.bodyString.contains("attacker"))
        let snapshot = try raw.decodeJSON(EndpointSnapshot.self)
        #expect(snapshot.serverName.isEmpty)
        #expect(snapshot.endpoints.isEmpty)

        // The client refuses an empty snapshot as unreadable, which is what
        // keeps the routes it already has.
        let harness = ClientHarness(server: server)
        defer { harness.close() }
        let refusal = await #expect(throws: APIError.self) {
            _ = try await harness.client(token: token).connectionMetadata()
        }
        guard let refusal else { return }
        switch refusal {
        case .transport:
            break
        default:
            Issue.record("Expected the client to refuse an empty snapshot as unreadable, got \(refusal)")
        }
    }

    @Test("Device names and pairRequestIds follow the Node sidecar's rules")
    func deviceNameAndPairRequestIdRules() {
        #expect(NativeCompanionServer.cleanDeviceName("  Ada's\u{0007}iPhone\n ") == "Ada's iPhone")
        #expect(NativeCompanionServer.cleanDeviceName("A\u{007F}\u{0085}\u{009F}\u{2028}\u{2029}B") == "A     B")
        let bidiFormatControls = "\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}\u{2066}\u{2067}\u{2068}\u{2069}\u{200E}\u{200F}\u{FEFF}"
        #expect(NativeCompanionServer.cleanDeviceName("A\(bidiFormatControls)B") == "A            B")
        #expect(NativeCompanionServer.cleanDeviceName("ع\u{200C}👩\u{200D}💻") == "ع\u{200C}👩\u{200D}💻")
        #expect(NativeCompanionServer.cleanDeviceName(nil) == "Companion")
        #expect(NativeCompanionServer.cleanDeviceName(String(repeating: "x", count: 80)).count == 60)

        #expect(NativeCompanionServer.validPairRequestId(UUID().uuidString) != nil)
        #expect(NativeCompanionServer.validPairRequestId("too-short") == nil)
        #expect(NativeCompanionServer.validPairRequestId("sixteen chars or more, with spaces") == nil)
        #expect(NativeCompanionServer.validPairRequestId(String(repeating: "a", count: 129)) == nil)
        #expect(NativeCompanionServer.validPairRequestId(nil) == nil)
    }
}
