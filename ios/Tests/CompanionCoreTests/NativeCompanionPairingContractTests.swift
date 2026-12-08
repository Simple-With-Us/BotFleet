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

    @Test("A paired phone searches exact native bot and room messages using the existing client")
    func pairedPhoneSearchesNativeTranscripts() async throws {
        let db = try DatabaseService(path: ":memory:")
        func storeBot(id: String, threadID: String) async throws {
            let raw = """
            {"id":"\(id)","threadId":"\(threadID)","name":"Ava","title":"Assistant","description":"",
             "notifications":false,"color":"#3366ff","unread":false,
             "modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1}
            """
            try await db.upsertBot(StoredBotRecord(id: id, name: "Ava", threadId: threadID, createdAt: 1, rawJSON: raw))
        }
        try await storeBot(id: "bot-a", threadID: "thread-bot")
        try await storeBot(id: "bot-b", threadID: "thread-ambiguous")
        try await storeBot(id: "bot-c", threadID: "thread-ambiguous")
        let room = Room(
            id: "room-a", threadId: "thread-room", name: "Engineering", memberIds: ["bot-a"],
            defaultResponder: .init(kind: "mentions"), bulletin: "", unread: false, createdAt: 1
        )
        try await db.insertNativeRoom(room)
        var legacy = room
        legacy.id = "legacy-room"
        legacy.threadId = "thread-legacy"
        legacy.name = "Legacy"
        try await db.upsertRoom(.init(
            id: legacy.id, name: legacy.name, threadId: legacy.threadId, createdAt: 1,
            rawJSON: String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self)
        ))
        for (id, owner) in [
            ("thread-bot", "bot-a"), ("thread-detached", "bot-a"), ("thread-ambiguous", "bot-b"),
            ("thread-orphan", nil), ("thread-legacy", nil)
        ] {
            try await db.upsertThread(ThreadRecord(id: id, title: id, botId: owner))
        }
        for (id, threadID) in [
            ("anchor-bot", "thread-bot"), ("anchor-room", room.threadId),
            ("anchor-legacy", legacy.threadId), ("anchor-detached", "thread-detached"),
            ("anchor-orphan", "thread-orphan"), ("anchor-ambiguous", "thread-ambiguous")
        ] {
            try await db.insertMessage(MessageRecord(
                id: id, threadId: threadID, role: "assistant", content: "📌 zirconium",
                createdAt: 12, metadataJSON: ##"{"from":{"botId":"bot-a","name":"Ava","color":"#3366ff"}}"##
            ))
        }
        try await db.insertMessage(MessageRecord(
            id: "hidden-metadata", threadId: "thread-bot", role: "assistant",
            content: #"{"id":"hidden-metadata","at":11,"role":"bot","kind":"text","text":"Visible only","debug":"zirconium"}"#,
            createdAt: 11
        ))
        try await db.insertMessage(MessageRecord(
            id: "newer-bot-message", threadId: "thread-bot", role: "assistant",
            content: "Newest bot reply", createdAt: 31
        ))
        try await db.insertMessage(MessageRecord(
            id: "newer-room-message", threadId: room.threadId, role: "assistant",
            content: "Newest room reply", createdAt: 32
        ))
        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code)
        let harness = ClientHarness(server: server)
        defer { harness.close() }

        let denied = await #expect(throws: APIError.self) {
            _ = try await harness.client(token: nil).search("zirconium")
        }
        #expect(denied?.statusCode == 401)
        let pairing = try await CompanionClient.pair(
            connection: harness.connection, credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName, session: harness.session
        )
        let client = harness.client(token: pairing.token)
        let hits = try await client.search("zirconium")
        #expect(Set(hits.map(\.messageId)) == ["anchor-bot", "anchor-room", "anchor-legacy"])

        let bot = try #require(hits.first { $0.messageId == "anchor-bot" })
        #expect(bot.threadId == "thread-bot" && bot.botId == "bot-a" && bot.groupId == nil)
        #expect(bot.name == "Ava" && bot.task == nil && bot.onActivePath)
        #expect(bot.role == .bot && bot.kind == .text && bot.at == 12_000)
        #expect(bot.snippet == "📌 zirconium" && bot.matchStart == 3 && bot.matchLength == 9)
        let roomHit = try #require(hits.first { $0.messageId == "anchor-room" })
        #expect(roomHit.threadId == room.threadId && roomHit.groupId == room.id && roomHit.botId == nil)
        #expect(roomHit.name == "Engineering" && roomHit.from == "Ava" && roomHit.task == nil)

        for hit in [bot, roomHit] {
            let latest = try await client.messages(threadId: hit.threadId, limit: 1)
            #expect(latest.messages.allSatisfy { $0.id != hit.messageId })
            let focus = try await client.messages(threadId: hit.threadId, around: hit.messageId, limit: 1)
            #expect(focus.messages.map(\.id) == [hit.messageId])
            #expect(focus.messages.first?.text == "📌 zirconium")
        }
        let foreignAnchor = await #expect(throws: APIError.self) {
            _ = try await client.messages(threadId: roomHit.threadId, around: bot.messageId, limit: 1)
        }
        #expect(foreignAnchor?.statusCode == 404)

        let raw = try await db.search(query: "zirconium")
        let wire = await server.handleRequest(CompanionHTTPRequest(
            method: "GET", path: "/api/search?q=zirconium",
            headers: ["Authorization": "Bearer \(pairing.token)"]
        ))
        let decoded = try wire.decodeJSON(CompanionSearchResponse.self)
        #expect(decoded.results == raw.map(CompanionSearchItem.init(from:)))
        #expect(decoded.hits == hits)
        #expect(hits.map(\.messageId) == raw.map(\.id).filter(Set(hits.map(\.messageId)).contains))
        // All top-ranked rows in the first fallback window are unopenable.
        // The phone's limit counts eligible hits, while legacy callers still
        // receive the original ranked page.
        for index in 0..<34 {
            try await db.insertMessage(MessageRecord(
                id: "unopenable-\(index)", threadId: "thread-orphan", role: "user",
                content: "titanite titanite titanite", createdAt: 10
            ))
        }
        try await db.insertMessage(MessageRecord(
            id: "room-later", threadId: room.threadId, role: "user",
            content: "The range marker is titanite and will appear after other matches.", createdAt: 12
        ))
        let rawLimited = try await db.search(query: "titanite", limit: 1)
        #expect(rawLimited.first?.threadId == "thread-orphan")
        let limited = try await client.search("titanite", limit: 1)
        #expect(limited.map(\.messageId) == ["room-later"])
        let missing = try await client.search("no-such-fixture-word")
        #expect(missing.isEmpty)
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

    @Test("Indexed room lookup preserves stored room and conversation identity")
    func indexedRoomLookupPreservesIdentity() async throws {
        let db = try DatabaseService(path: ":memory:")
        func rawRoom(id: String, threadID: String) -> String {
            """
            {"id":"\(id)","threadId":"\(threadID)","name":"Room","memberIds":[],
            "defaultResponder":{"kind":"mentions"},"bulletin":"","unread":false,"createdAt":1}
            """
        }
        for (id, decodedID, decodedThread) in [
            ("room-a", "room-a", "thread-room"),
            ("wrong-id", "another-room", "thread-room"),
            ("wrong-thread", "wrong-thread", "another-thread"),
        ] {
            try await db.upsertRoom(StoredRoomRecord(
                id: id, name: "Room", threadId: "thread-room", createdAt: 1,
                rawJSON: rawRoom(id: decodedID, threadID: decodedThread)
            ))
        }
        #expect(try await db.loadRoom(id: "room-a")?.threadId == "thread-room")
        for id in ["missing", "wrong-id", "wrong-thread", "room-a\0suffix"] {
            #expect(try await db.loadRoom(id: id) == nil)
        }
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

    @Test("A loopback phone pairs, reads native history, and resumes its event stream")
    func pairedPhoneReadsAndResumesOverLoopback() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(ThreadRecord(id: "thread-a", title: "Main", botId: "bot-a"))
        try await db.insertMessage(MessageRecord(
            id: "loopback-message", threadId: "thread-a", role: "assistant",
            content: "Fixture response", createdAt: 12
        ))
        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var deviceId: String?
        var stage = "binding the listener"
        do {
            let port = try #require(try await server.startListening(port: 0))
            let endpoint = try #require(CompanionEndpoint.direct(
                host: "127.0.0.1", port: Int(port), priority: 0
            ))
            await server.setEndpointAdvertisement(
                CompanionEndpointAdvertisement(serverName: "Loopback Fixture", endpoints: [endpoint])
            )
            let connection = Connection(name: "Loopback Fixture", host: "127.0.0.1", port: Int(port))
            stage = "checking health and pairing"
            let pairing = try await CompanionClient.pairFirstReachable(
                connection: connection, credential: PairingFixture.code,
                deviceName: PairingFixture.deviceName, session: session
            )
            deviceId = pairing.response.device.id
            let client = CompanionClient(
                connection: pairing.connection, token: pairing.response.token, session: session
            )

            stage = "reading the cold event hello"
            let cold = try await Self.readSocketFrames(client: client, since: nil, count: 1)
            guard case .hello(let cursor, let coldResumed) = try #require(cold.first).frame else {
                Issue.record("Expected a cold hello from the native event stream")
                throw SocketFixtureError.unexpectedFrame
            }
            #expect(!cursor.isEmpty)
            #expect(!coldResumed)
            stage = "hydrating the fleet"
            let fleet = try await client.fleet(messages: 1)
            #expect(fleet.bots.map(\.id) == ["bot-a"])
            #expect(fleet.bots.first?.messages?.map(\.id) == ["loopback-message"])
            stage = "reading thread history"
            let page = try await client.messages(threadId: "thread-a", limit: 1)
            #expect(page.messages.map(\.text) == ["Fixture response"])
            #expect(page.messages.map(\.at) == [12_000])
            #expect(page.hasMore == false)

            let notification = NotificationFrame(
                kind: "done", botId: "bot-a", botName: "Ava", threadId: "thread-a",
                title: "Fixture Complete", body: "A replayable fixture event."
            )
            let seq = await server.publishNotification(notification)
            stage = "resuming the event stream"
            let replay = try await Self.readSocketFrames(client: client, since: cursor, count: 2)
            guard case .hello(let replayCursor, let resumed) = replay[0].frame,
                  case .notify(let replayedNotification) = replay[1].frame else {
                Issue.record("Expected a resumed hello followed by the missed notification")
                throw SocketFixtureError.unexpectedFrame
            }
            #expect(resumed)
            #expect(replayCursor.hasSuffix(":\(seq)"))
            #expect(replay[1].seq == seq)
            #expect(replayedNotification == notification)
            stage = "checking authenticated metadata"
            let metadata = try await client.connectionMetadata()
            #expect(metadata.serverName == "Loopback Fixture")
            #expect(metadata.endpoints == [endpoint])
        } catch {
            if let deviceId { await server.revokeDevice(id: deviceId) }
            await server.stopListening()
            Issue.record("Loopback fixture failed while \(stage): \(error.localizedDescription)")
            return
        }
        if let deviceId { await server.revokeDevice(id: deviceId) }
        await server.stopListening()
    }

    @Test("The paired phone exports a complete native conversation in Markdown and JSON")
    func pairedPhoneExportsNativeConversation() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        let threadId = "export-secondary"
        let title = "Release Checklist"
        let roomThreadId = "export-room"
        let nativeRoom = Room(
            id: "typed-export-room", threadId: "export-native-room", name: "Native Release Room",
            memberIds: ["bot-a"], defaultResponder: .init(kind: "mentions"), bulletin: "", unread: false, createdAt: 2_000
        )
        try await db.insertNativeRoom(nativeRoom)
        for thread in [
            ThreadRecord(id: "thread-a", title: "Main", botId: "bot-a"),
            ThreadRecord(id: threadId, title: title, botId: "bot-a"),
            ThreadRecord(id: roomThreadId, title: "Release Room"),
            ThreadRecord(id: "routine:export-fixture", title: "Internal Routine", botId: "bot-a"),
            ThreadRecord(id: "export-orphan", title: "Orphan")
        ] {
            try await db.upsertThread(thread)
        }
        try await db.upsertRoom(StoredRoomRecord(
            id: "room-export", name: "Release Room", threadId: roomThreadId, createdAt: 1,
            rawJSON: #"{"id":"room-export","name":"Release Room","threadId":"export-room","memberIds":["bot-a"],"defaultResponder":{"kind":"mentions"},"bulletin":"","unread":false,"createdAt":1}"#
        ))

        let privateMetadata = "private-metadata-export-canary"
        let privateArchiveCanary = "opaque-imported-message-export-canary"
        let attachmentPath = "/fixture/private-attachment-path.pdf"
        let recordingPath = "/fixture/private-recording.wav"
        let recordedText = "The recording's readable transcript."
        let importedMessageId = "export-imported-user"
        let importedEnvelope = #"{"id":"\#(importedMessageId)","at":1793300000500,"role":"user","kind":"text","privateArchiveCanary":"\#(privateArchiveCanary)"}"#
        let recordedMessageId = "export-imported-recording"
        let recordingEnvelope = #"{"id":"\#(recordedMessageId)","at":1793300000600,"role":"user","kind":"text","recording":{"path":"\#(recordingPath)","transcript":"\#(recordedText)","mime":"audio/wav","engine":"apple-on-device"}}"#
        let screenPixels = Data("screen-pixel-export-canary".utf8).base64EncodedString()
        let userText = #"{"question":"Révision 🌱"}"#
        let replyText = "The release checklist is ready."
        let screenId = "export-screen"
        let history = (1...505).map { index in
            MessageRecord(
                id: "export-history-\(String(format: "%03d", index))", threadId: threadId, role: "user",
                content: "History line \(index)", createdAt: 20
            )
        }
        let expectedMessages = [
            MessageRecord(id: "export-user", threadId: threadId, role: "user", content: userText, createdAt: 18),
            MessageRecord(
                id: "assistant-export", threadId: threadId, role: "assistant", content: replyText, createdAt: 19,
                metadataJSON: ##"{"from":{"botId":"bot-a","name":"Ava","color":"#3366ff"},"internalDetail":"\##(privateMetadata)"}"##
            ),
            MessageRecord(
                id: "export-attachment", threadId: threadId, role: "user",
                content: "Attachment\n\n<attached-file path=\"\(attachmentPath)\" />", createdAt: 19.5
            )
        ] + history + [
            MessageRecord(
                id: importedMessageId, threadId: threadId, role: "user", kind: "text", content: importedEnvelope,
                createdAt: 1_793_300_000.5
            ),
            MessageRecord(
                id: recordedMessageId, threadId: threadId, role: "user", kind: "text", content: recordingEnvelope,
                createdAt: 1_793_300_000.6
            ),
            MessageRecord(
                id: screenId, threadId: threadId, role: "assistant", kind: "screen",
                content: #"{"id":"\#(screenId)","at":1793300001000,"role":"bot","kind":"screen","png":"\#(screenPixels)","mime":"image/png"}"#,
                createdAt: 1_793_300_001
            )
        ]
        let otherText = "This message belongs to a different thread."
        let roomText = "The room has its own release note."
        let nativeRoomText = "The native room's separate release note."
        try await db.insertMessagesBatch(expectedMessages + [
            MessageRecord(id: "export-main-msg", threadId: "thread-a", role: "user", content: otherText),
            MessageRecord(id: "export-room-msg", threadId: roomThreadId, role: "user", content: roomText),
            MessageRecord(id: "export-native-room-msg", threadId: nativeRoom.threadId, role: "user", content: nativeRoomText),
            MessageRecord(id: "export-routine-msg", threadId: "routine:export-fixture", role: "user", content: otherText),
            MessageRecord(id: "export-orphan-msg", threadId: "export-orphan", role: "user", content: otherText)
        ])

        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code)
        let harness = ClientHarness(server: server)
        defer { harness.close() }
        let paired = try await CompanionClient.pair(
            connection: harness.connection, credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName, session: harness.session
        )
        let client = harness.client(token: paired.token)
        let preview = try await client.messages(threadId: threadId, limit: 1)
        #expect(preview.messages.map(\.id) == [screenId])
        #expect(preview.hasMore == true)

        let markdownExport = try await client.export(threadId: threadId, format: "markdown")
        #expect(markdownExport.filename == "Release Checklist.md")
        #expect(markdownExport.contentType == "text/markdown; charset=utf-8")
        let markdown = try #require(String(data: markdownExport.data, encoding: .utf8))
        #expect(markdown.hasPrefix("# \(title)\n"))
        #expect(markdown.contains("**User:**\n\n\(userText)"))
        #expect(markdown.contains("**Ava:**\n\n\(replyText)"))
        #expect(markdown.contains("[file attachment]"))
        #expect(markdown.contains(recordedText))
        #expect(markdown.contains("> [screen capture]"))
        let historyLines = markdown.components(separatedBy: "\n").filter { $0.hasPrefix("History line ") }
        #expect(historyLines == history.map(\.content))

        let jsonExport = try await client.export(threadId: threadId, format: "json")
        #expect(jsonExport.filename == "Release Checklist.json")
        #expect(jsonExport.contentType == "application/json")
        let json = try #require(JSONSerialization.jsonObject(with: jsonExport.data) as? [String: Any])
        #expect(json["name"] as? String == title)
        #expect(json["threadId"] as? String == threadId)
        let messages = try #require(json["messages"] as? [[String: Any]])
        #expect(messages.compactMap { $0["id"] as? String } == expectedMessages.map(\.id))
        #expect(messages.first?["text"] as? String == userText)
        #expect(messages.first?["role"] as? String == "user")
        let reply = try #require(messages.first { $0["id"] as? String == "assistant-export" })
        #expect(reply["text"] as? String == replyText)
        #expect(reply["role"] as? String == "bot")
        #expect((reply["from"] as? [String: Any])?["name"] as? String == "Ava")
        let importedMessage = try #require(messages.first { $0["id"] as? String == importedMessageId })
        #expect(importedMessage["role"] as? String == "user")
        #expect(importedMessage["kind"] as? String == "text")
        #expect(importedMessage["at"] as? Double == 1_793_300_000_500)
        #expect(importedMessage["text"] == nil)
        let recording = try #require(messages.first { $0["id"] as? String == recordedMessageId })
        #expect(recording["text"] as? String == recordedText)
        #expect(recording["recording"] == nil)
        let screen = try #require(messages.last)
        #expect(screen["kind"] as? String == "screen")
        #expect(screen["at"] as? Double == 1_793_300_001_000)
        #expect(screen["png"] == nil)
        #expect(screen["mime"] == nil)

        let jsonText = try #require(String(data: jsonExport.data, encoding: .utf8))
        for output in [markdown, jsonText] {
            #expect(!output.contains(privateMetadata))
            #expect(!output.contains(importedEnvelope))
            #expect(!output.contains(privateArchiveCanary))
            #expect(!output.contains("privateArchiveCanary"))
            #expect(!output.contains(screenPixels))
            #expect(!output.contains(otherText))
            #expect(!output.contains(roomText))
            #expect(!output.contains(nativeRoomText))
            #expect(!output.contains(attachmentPath))
            #expect(!output.contains(recordingPath))
        }

        let exportURL = try #require(harness.connection.baseURL?.appending(path: "api/threads/\(threadId)/export"))
        var request = URLRequest(url: exportURL)
        request.setValue("Bearer \(paired.token)", forHTTPHeaderField: "Authorization")
        let (defaultData, response) = try await harness.session.data(for: request)
        let defaultExport = try #require(response as? HTTPURLResponse)
        #expect(defaultExport.statusCode == 200)
        #expect(defaultExport.value(forHTTPHeaderField: "Content-Disposition") == #"attachment; filename="Release Checklist.md""#)
        #expect(defaultExport.value(forHTTPHeaderField: "Cache-Control")?.contains("no-store") == true)
        #expect(defaultData == markdownExport.data)

        let primaryExport = try await client.export(threadId: "thread-a", format: "markdown")
        #expect(primaryExport.filename == "Ava.md")
        let primaryMarkdown = try #require(String(data: primaryExport.data, encoding: .utf8))
        #expect(primaryMarkdown.contains(otherText))
        #expect(!primaryMarkdown.contains(userText))

        let roomExport = try await client.export(threadId: roomThreadId, format: "markdown")
        #expect(roomExport.filename == "Release Room.md")
        let roomMarkdown = try #require(String(data: roomExport.data, encoding: .utf8))
        #expect(roomMarkdown.contains(roomText))
        #expect(!roomMarkdown.contains(userText))
        #expect(!roomMarkdown.contains(nativeRoomText))

        let typedRoomExport = try await client.export(threadId: nativeRoom.threadId, format: "markdown")
        #expect(typedRoomExport.filename == "Native Release Room.md")
        let typedRoomMarkdown = try #require(String(data: typedRoomExport.data, encoding: .utf8))
        #expect(typedRoomMarkdown.contains(nativeRoomText))
        #expect(!typedRoomMarkdown.contains(roomText))

        let unsupported = await #expect(throws: APIError.self) {
            _ = try await client.export(threadId: threadId, format: "pdf")
        }
        #expect(unsupported?.statusCode == 400)
        // A room row claiming a retained bot's thread makes the owner ambiguous.
        var collision = nativeRoom
        collision.id = "collision"
        collision.threadId = threadId
        try await db.upsertRoom(.init(
            id: collision.id, name: collision.name, threadId: collision.threadId, createdAt: 1,
            rawJSON: String(decoding: try JSONEncoder().encode(collision), as: UTF8.self)
        ))
        for deniedThread in ["export-missing", "export-orphan", "routine:export-fixture", threadId] {
            let denied = await #expect(throws: APIError.self) {
                _ = try await client.export(threadId: deniedThread, format: "json")
            }
            #expect(denied?.statusCode == 404)
        }
        let unauthenticated = await #expect(throws: APIError.self) {
            _ = try await harness.client(token: nil).export(threadId: nativeRoom.threadId, format: "json")
        }
        #expect(unauthenticated?.statusCode == 401)
        #expect(await server.revokeDevice(id: paired.device.id))
        let revoked = await #expect(throws: APIError.self) {
            _ = try await client.export(threadId: nativeRoom.threadId, format: "json")
        }
        #expect(revoked?.statusCode == 401)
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
            let export = try await client.export(threadId: "thread-a", format: "json")
            let envelope = try #require(JSONSerialization.jsonObject(with: export.data) as? [String: Any])
            let messages = try #require(envelope["messages"] as? [[String: Any]])
            #expect(export.filename == "Ava.json")
            #expect(messages.count == 204)
            #expect(messages.first?["id"] as? String == "message-0")
            #expect(messages.last?["id"] as? String == "message-203")
        } catch {
            await server.stopListening()
            throw error
        }
        await server.stopListening()
        #expect(await server.listeningPort == nil)
    }

    @Test("Paired fleet hydration preserves stored activity and reports native window turns")
    func pairedFleetShowsWindowTurns() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        let snapshot = try await NativeDesktopFleetSource(database: db).snapshot(messageLimit: 0)
        var storedBusy = try #require(snapshot.fleet.bots.first)
        storedBusy.id = "bot-stored-busy"
        storedBusy.busy = true
        storedBusy.inflightThreadId = "thread-stored-busy"
        var fleet = Fleet(bots: snapshot.fleet.bots + [storedBusy], groups: [])

        NativeCompanionServer.projectNativeChatActivity([], otherTurns: ["desktop-task": "bot-a"], into: &fleet)

        #expect(fleet.bots.first?.busy == true)
        #expect(fleet.bots.first?.inflightThreadId == "desktop-task")
        #expect(fleet.bots.last?.busy == true)
        #expect(fleet.bots.last?.inflightThreadId == "thread-stored-busy")

        NativeCompanionServer.projectNativeChatActivity(
            [.bot(id: "bot-a", threadId: "phone-task")],
            otherTurns: ["desktop-task": "bot-a"], into: &fleet
        )
        #expect(fleet.bots.first?.inflightThreadId == "phone-task")
    }

    @Test("Native chat validates typed request bodies before looking up their destination")
    func nativeChatValidatesTypedRequestBodies() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(ThreadRecord(id: "thread-a", title: "Fixture", botId: "bot-a"))
        let chat = NativeCompanionChat(database: db) { _, _, _, _, _ in
            Issue.record("An invalid request reached native chat admission.")
            throw NativeCompanionChat.Failure.unavailable
        }
        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code, nativeChat: chat)
        let harness = ClientHarness(server: server)
        defer { harness.close() }
        let pairing = try await CompanionClient.pair(
            connection: harness.connection, credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName, session: harness.session
        )
        func post(_ path: String, _ body: String?) async -> CompanionHTTPResponse {
            await server.handleRequest(.init(
                method: "POST", path: path, headers: ["Authorization": "Bearer \(pairing.token)"],
                body: body.map { Data($0.utf8) }
            ))
        }

        let requiredRoutes = [
            "/api/bots/missing/messages", "/api/groups/missing/messages",
            "/api/bots/missing/interrupt", "/api/groups/missing/interrupt",
        ]
        let invalidIDs = ["{}", #"{"threadId":null}"#, #"{"threadId":7}"#, #"{"threadId":""}"#, #"{"threadId":"bad id"}"#]
        for path in requiredRoutes {
            for body in invalidIDs {
                let response = await post(path, body)
                #expect(response.statusCode == 400)
                #expect(try response.decodeJSON([String: String].self)["error"] == "A valid conversation ID is required.")
            }
        }

        let send = "/api/bots/bot-a/messages"
        for malformed in [nil, "", "{", "[]", "null"] as [String?] {
            let response = await post(send, malformed)
            #expect(response.statusCode == 400)
            #expect(try response.decodeJSON([String: String].self)["error"] == "A JSON object is required.")
        }
        for (path, body) in [
            (send, #"{"threadId":"thread-a","text":"Fixture","idempotencyKey":"fixture","recording":null}"#),
            ("/api/bots/bot-a/interrupt", #"{"threadId":"thread-a","text":"Fixture"}"#),
        ] {
            let response = await post(path, body)
            #expect(response.statusCode == 400)
            #expect(try response.decodeJSON([String: String].self)["error"] == "Native chat does not support those message options.")
        }
        let badText = await post(send, #"{"threadId":"thread-a","text":true,"idempotencyKey":"fixture"}"#)
        let badRequestID = await post(send, #"{"threadId":"thread-a","text":"Fixture","idempotencyKey":false}"#)
        #expect(badText.statusCode == 400)
        #expect(try badText.decodeJSON([String: String].self)["error"] == "A valid message is required.")
        #expect(badRequestID.statusCode == 400)
        #expect(try badRequestID.decodeJSON([String: String].self)["error"] == "A valid idempotency key is required.")

        let mismatch = await post(send, #"{"threadId":"another-thread","text":"Fixture","idempotencyKey":"fixture"}"#)
        #expect(mismatch.statusCode == 409)
        #expect(try mismatch.decodeJSON([String: String].self)["error"] == "This conversation changed. Reload and try again.")
        let detached = "/api/bots/bot-a/threads/thread-task/messages"
        #expect(await post(detached, #"{"threadId":null,"text":"Fixture","idempotencyKey":"fixture"}"#).statusCode == 400)
        #expect(await post(detached, #"{"threadId":"another-thread","text":"Fixture","idempotencyKey":"fixture"}"#).statusCode == 409)
        #expect(await post(detached, #"{"text":"Fixture","idempotencyKey":"fixture"}"#).statusCode == 404)
    }

    @Test("Paired phone sends and stops native conversations without losing the sequenced events")
    func pairedPhoneSendsAndStopsNativeChat() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        for thread in [
            ThreadRecord(id: "thread-a", title: "Main", botId: "bot-a"),
            ThreadRecord(id: "thread-task", title: "Task", botId: "bot-a"),
            ThreadRecord(id: "thread-room", title: "Room"),
            ThreadRecord(id: "thread-foreign", title: "Foreign", botId: "bot-foreign")
        ] {
            try await db.upsertThread(thread)
        }
        let room = #"""
        {"id":"room-a","threadId":"thread-room","name":"Room","memberIds":["bot-a"],
        "defaultResponder":{"kind":"member","botId":"bot-a"},"bulletin":"","unread":false,"createdAt":1}
        """#
        try await db.upsertRoom(StoredRoomRecord(
            id: "room-a", name: "Room", threadId: "thread-room", createdAt: 1, rawJSON: room
        ))
        let turn = SocketTurnFixture(database: db)
        let chat = NativeCompanionChat(database: db) { _, threadID, text, roomID, messageID in
            try await turn.start(threadID: threadID, text: text, roomID: roomID, messageID: messageID)
        }
        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code, nativeChat: chat)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        var deviceID: String?
        do {
            let port = try #require(try await server.startListening(port: 0))
            let connection = Connection(name: "Chat Fixture", host: "127.0.0.1", port: Int(port))
            let pairing = try await CompanionClient.pair(
                connection: connection, credential: PairingFixture.code,
                deviceName: PairingFixture.deviceName, session: session
            )
            deviceID = pairing.device.id
            let client = CompanionClient(connection: connection, token: pairing.token, session: session)
            let cold = try await Self.readSocketFrames(client: client, since: nil, count: 1)
            guard case .hello(let cursor, false) = cold[0].frame else { throw SocketFixtureError.unexpectedFrame }
            let response = try await client.send(
                text: "Fixture prompt", toBot: "bot-a", threadId: "thread-a", idempotencyKey: "native-send"
            )
            #expect(response.ok == true)
            #expect(response.threadId == "thread-a")
            let replay = try await Self.readSocketFrames(client: client, since: cursor, count: 7)
            guard case .hello(_, true) = replay[0].frame,
                  case .bot(let busyBot) = replay[1].frame,
                  case .message(let threadID, let prompt) = replay[2].frame,
                  case .runtime(let delta) = replay[3].frame,
                  case .runtime(let reasoning) = replay[4].frame,
                  case .runtime(let suppressed) = replay[5].frame,
                  case .message(_, let reply) = replay[6].frame else {
                throw SocketFixtureError.unexpectedFrame
            }
            #expect(busyBot.busy == true)
            #expect(busyBot.tasks?.map(\.threadId) == ["thread-task"])
            #expect(threadID == "thread-a")
            #expect(prompt.role == .user)
            #expect(prompt.text == "Fixture prompt")
            #expect(delta.threadId == threadID)
            #expect(delta.type == "content.delta")
            #expect(delta.delta == SocketTurnFixture.fixturePrefix)
            #expect(reasoning.delta == "Unrelated reasoning.")
            #expect(suppressed.delta == "")
            #expect(reply.role == .bot)
            #expect(reply.text?.contains("«redacted") == true)
            #expect(reply.text?.contains(SocketTurnFixture.fixtureSuffix) == false)
            #expect(replay.dropFirst().compactMap(\.seq) == [1, 2, 3, 4, 5, 6])
            let streamID = try #require(cursor.split(separator: ":").first)
            let lastSeq = try #require(replay[6].seq)
            let liveCursor = "\(streamID):\(lastSeq)"
            let working = try await client.fleet(messages: 0)
            #expect(working.bots.first?.busy == true)
            #expect(working.bots.first?.inflightThreadId == threadID)
            #expect(working.supportsDirectConversationSend)
            #expect(working.nativeChatTextOnly)

            for suffix in ["messages", "interrupt"] {
                let legacyWrite = await server.handleRequest(.init(
                    method: "POST",
                    path: "/api/threads/thread-a/\(suffix)",
                    headers: ["Authorization": "Bearer \(pairing.token)"],
                    jsonString: #"{"content":"Fixture legacy mutation"}"#
                ))
                #expect(legacyWrite.statusCode == 403)
            }
            #expect(try await db.loadThread(id: threadID)?.botId == "bot-a")
            #expect(try await db.loadMessage(id: prompt.id)?.content == "Fixture prompt")

            let duplicate = try await client.send(
                text: "Fixture prompt", toBot: "bot-a", threadId: "thread-a", idempotencyKey: "native-send"
            )
            #expect(duplicate.threadId == threadID)
            #expect(await turn.starts.count == 1)
            let badStop = await #expect(throws: APIError.self) {
                try await client.interrupt(botId: "bot-a", threadId: "thread-task")
            }
            #expect(badStop?.statusCode == 409)
            let staleSend = await #expect(throws: APIError.self) {
                try await client.send(
                    text: "Other task", toBot: "bot-a", threadId: "thread-task", idempotencyKey: "stale"
                )
            }
            #expect(staleSend?.statusCode == 409)
            let foreignSend = await #expect(throws: APIError.self) {
                try await client.send(
                    text: "Foreign task", toBot: "bot-a", otherThread: "thread-foreign", idempotencyKey: "foreign"
                )
            }
            #expect(foreignSend?.statusCode == 404)
            let unsupportedSend = await #expect(throws: APIError.self) {
                try await client.send(
                    text: "Queue", toBot: "bot-a", threadId: "thread-a", idempotencyKey: "queue", busyDelivery: "queue"
                )
            }
            #expect(unsupportedSend?.statusCode == 400)
            let recordingSend = await #expect(throws: APIError.self) {
                try await client.send(
                    text: "Dictated draft", toBot: "bot-a", threadId: "thread-a", idempotencyKey: "audio",
                    recording: IncomingRecording(path: "synthetic-recording.wav", transcript: "Dictated draft")
                )
            }
            #expect(recordingSend?.statusCode == 400)
            #expect(await turn.starts.count == 1)
            let forgedClient = CompanionClient(connection: connection, token: "bf_tok_unpaired_fixture", session: session)
            let forged = await #expect(throws: APIError.self) {
                try await forgedClient.interrupt(botId: "bot-a", threadId: "thread-a")
            }
            #expect(forged?.isUnauthorized == true)

            try await client.interrupt(botId: "bot-a", threadId: "thread-a")
            let stopped = try await Self.readSocketFrames(client: client, since: liveCursor, count: 3)
            guard case .hello(_, true) = stopped[0].frame,
                  case .runtime(let ending) = stopped[1].frame,
                  case .bot(let idleBot) = stopped[2].frame else { throw SocketFixtureError.unexpectedFrame }
            #expect(ending.type == "turn.aborted")
            #expect(ending.threadId == threadID)
            #expect(idleBot.busy == false)
            #expect(idleBot.inflightThreadId == nil)
            let page = try await client.messages(threadId: threadID)
            #expect(page.messages.map(\.id) == [prompt.id])

            let task = try await client.send(
                text: "Task prompt", toBot: "bot-a", otherThread: "thread-task", idempotencyKey: "task"
            )
            #expect(task.threadId == "thread-task")
            try await client.interrupt(botId: "bot-a", threadId: "thread-task")
            var configuredRoom = try JSONDecoder().decode(Room.self, from: Data(room.utf8))
            for policy in ["mentions", "everyone"] {
                configuredRoom.defaultResponder = GroupResponder(kind: policy)
                try await db.upsertRoom(StoredRoomRecord(
                    id: "room-a", name: "Room", threadId: "thread-room", createdAt: 1,
                    rawJSON: String(decoding: try JSONEncoder().encode(configuredRoom), as: UTF8.self)
                ))
                let unsupported = await #expect(throws: APIError.self) {
                    try await client.send(
                        text: "Room prompt", toRoom: "room-a", threadId: "thread-room", idempotencyKey: policy
                    )
                }
                #expect(unsupported?.statusCode == 409)
            }
            #expect(await turn.starts.count == 2)
            configuredRoom.defaultResponder = GroupResponder(kind: "member", botId: "former-member")
            try await db.upsertRoom(StoredRoomRecord(
                id: "room-a", name: "Room", threadId: "thread-room", createdAt: 1,
                rawJSON: String(decoding: try JSONEncoder().encode(configuredRoom), as: UTF8.self)
            ))
            let roomRequestID = UUID().uuidString
            try await client.send(text: "Room prompt", toRoom: "room-a", threadId: "thread-room", idempotencyKey: roomRequestID)
            let workingRoom = try await client.fleet(messages: 0)
            #expect(workingRoom.groups.first?.isWorking == true)
            try await client.interrupt(groupId: "room-a", threadId: "thread-room")
            let roomPage = try await client.messages(threadId: "thread-room")
            #expect(roomPage.messages.map(\.text) == ["Room prompt"])
            configuredRoom.defaultResponder = GroupResponder(kind: "everyone")
            configuredRoom.memberIds = []
            try await db.upsertRoom(StoredRoomRecord(
                id: "room-a", name: "Room", threadId: "thread-room", createdAt: 1,
                rawJSON: String(decoding: try JSONEncoder().encode(configuredRoom), as: UTF8.self)
            ))
            func roomRetry(_ text: String, threadID: String = "thread-room", authenticated: Bool = true) async throws
                -> CompanionHTTPResponse {
                let body = try JSONEncoder().encode(["text": text, "threadId": threadID, "idempotencyKey": roomRequestID])
                return await server.handleRequest(.init(
                    method: "POST", path: "/api/groups/room-a/messages",
                    headers: authenticated ? ["Authorization": "Bearer \(pairing.token)"] : [:], body: body
                ))
            }
            let retry = try await roomRetry("Room prompt")
            #expect(retry.statusCode == 202)
            struct Receipt: Decodable {
                let threadId: String
                let messageId: String
            }
            let replayed = try retry.decodeJSON(Receipt.self)
            #expect(replayed.threadId == "thread-room")
            #expect(replayed.messageId == roomPage.messages.first?.id)
            let conflict = try await roomRetry("Different room prompt")
            #expect(conflict.statusCode == 409)
            #expect(try conflict.decodeJSON([String: String].self)["error"] == "This idempotency key was already used for a different message.")
            #expect(try await roomRetry("Room prompt", threadID: "thread-task").statusCode == 409)
            #expect(try await roomRetry("Room prompt", authenticated: false).statusCode == 401)
            await #expect(throws: NativeCompanionChat.Failure.unsupportedRoomResponder) {
                _ = try await chat.submit(
                    .room(id: "room-a", threadId: "thread-room"), text: "Room prompt",
                    requestID: roomRequestID, deviceID: UUID().uuidString
                )
            }
            #expect(await turn.starts.map(\.threadID) == ["thread-a", "thread-task", "thread-room"])
            #expect(await turn.starts.last?.roomID == "room-a")
        } catch {
            if let deviceID { await server.revokeDevice(id: deviceID) }
            await turn.finish()
            await server.stopListening()
            throw error
        }
        if let deviceID { await server.revokeDevice(id: deviceID) }
        await turn.finish()
        await server.stopListening()
    }

    @Test("Busy projection follows the phone reservation before reader install and clears on failed admission")
    func rosterBusyDuringPendingPhoneAdmission() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(ThreadRecord(id: "thread-a", title: "Fixture", botId: "bot-a"))
        let bot = try #require(try await NativeDesktopFleetSource(database: db).botSummary(id: "bot-a"))
        let destination = NativeCompanionChat.Destination.bot(id: bot.id, threadId: bot.threadId)
        let (started, start) = AsyncStream<Void>.makeStream()
        let (release, finish) = AsyncStream<Void>.makeStream()
        let chat = NativeCompanionChat(database: db) { _, _, _, _, _ in
            start.yield(())
            for await _ in release { break }
            throw NativeDesktopChatError.turnAlreadyActive(threadId: bot.threadId)
        }
        let events = await chat.events()
        let submission = Task {
            defer { start.finish() }
            return try await chat.submit(destination, text: "Fixture", requestID: UUID().uuidString, deviceID: UUID().uuidString)
        }
        defer { finish.finish() }
        var starts = started.makeAsyncIterator()
        try #require(await starts.next() != nil)
        var fleet = Fleet(bots: [bot], groups: [])
        NativeCompanionServer.projectNativeChatActivity(await chat.activeDestinations(), otherTurns: [:], into: &fleet)
        #expect(fleet.bots.first?.busy == true)
        #expect(fleet.bots.first?.inflightThreadId == bot.threadId)

        finish.finish()
        await #expect(throws: NativeCompanionChat.Failure.busy) { _ = try await submission.value }
        #expect(await chat.activeDestinations().isEmpty)
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                for await event in events {
                    if case .busy(let target, false) = event, target == destination { return }
                }
                throw SocketFixtureError.missingFrames
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw SocketFixtureError.timeout
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    private actor SocketTurnFixture {
        static let fixturePrefix = "sk_"
        static let fixtureSuffix = "live_" + String(repeating: "0", count: 14)

        struct Start: Sendable {
            var threadID: String
            var roomID: String?
        }

        let database: DatabaseService
        private(set) var starts: [Start] = []
        private var continuations: [AsyncStream<Frame>.Continuation] = []

        init(database: DatabaseService) {
            self.database = database
        }

        func start(threadID: String, text: String, roomID: String?, messageID: String) async throws -> AsyncStream<Frame> {
            try await database.insertMessage(MessageRecord(
                id: messageID, threadId: threadID, role: "user", content: text, createdAt: 13
            ))
            starts.append(Start(threadID: threadID, roomID: roomID))
            let (stream, continuation) = AsyncStream<Frame>.makeStream()
            continuations.append(continuation)
            if threadID == "thread-a" {
                for (delta, kind) in [
                    (Self.fixturePrefix, "assistant_text"),
                    ("Unrelated reasoning.", "reasoning_text"),
                    (Self.fixtureSuffix, "assistant_text")
                ] {
                    continuation.yield(.runtime(RuntimeEvent(
                        type: "content.delta", threadId: threadID, delta: delta, streamKind: kind
                    )))
                }
                let settled = MessageRecord(
                    id: "assistant-fixture", threadId: threadID, role: "assistant",
                    content: Self.fixturePrefix + Self.fixtureSuffix, createdAt: 14
                )
                if let message = NativeDesktopFleetSource.message(from: settled) {
                    continuation.yield(.message(threadId: threadID, message: message))
                }
            }
            return stream
        }

        func finish() {
            for continuation in continuations { continuation.finish() }
            continuations.removeAll()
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
