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
            ("thread-orphan", nil), ("thread-legacy", nil), ("routine:fixture", "bot-a")
        ] {
            let title = id == "thread-detached" ? "Release Checklist" : id
            try await db.upsertThread(ThreadRecord(id: id, title: title, botId: owner))
        }
        for (id, threadID) in [
            ("anchor-bot", "thread-bot"), ("anchor-room", room.threadId),
            ("anchor-legacy", legacy.threadId), ("anchor-detached", "thread-detached"),
            ("anchor-orphan", "thread-orphan"), ("anchor-ambiguous", "thread-ambiguous"),
            ("anchor-routine", "routine:fixture")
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
            id: "retained-activity", threadId: "thread-detached", role: "assistant", kind: "activity",
            content: #"{"id":"retained-activity","at":7,"role":"bot","kind":"activity","tool":{"name":"Read","detail":"📌 zirconium in the checklist"},"debug":"fixturetransporttag"}"#,
            createdAt: 7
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
        #expect(Set(hits.map(\.messageId)) == [
            "anchor-bot", "anchor-room", "anchor-legacy", "anchor-detached", "retained-activity"
        ])
        let source = NativeDesktopFleetSource(database: db)
        #expect(try await source.searchFleet("zirconium") == hits)
        let retained = try #require(hits.first { $0.messageId == "retained-activity" })
        #expect(retained.botId == "bot-a" && retained.threadId == "thread-detached")
        #expect(retained.task == "Release Checklist" && retained.kind == .activity)
        #expect(retained.snippet == "📌 zirconium in the checklist" && retained.matchStart == 3)
        let retainedPage = try await client.messages(threadId: retained.threadId, around: retained.messageId, limit: 1)
        #expect(retainedPage.messages.map(\.id) == [retained.messageId])
        let wrongThread = await #expect(throws: APIError.self) {
            _ = try await client.messages(threadId: "thread-bot", around: retained.messageId, limit: 1)
        }
        #expect(wrongThread?.statusCode == 404)
        #expect(try await client.search("fixturetransporttag").isEmpty)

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
        #expect(decoded.results.map(\.id) == raw.map(\.id).filter { $0 != "hidden-metadata" })
        let readableActivity = try #require(decoded.results.first { $0.id == retained.messageId })
        #expect(readableActivity.content == "📌 zirconium in the checklist")
        let scoped = try await client.search("zirconium", inThread: retained.threadId)
        #expect(Set(scoped.map(\.messageId)) == ["anchor-detached", "retained-activity"])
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

    @Test("Native Room pin PATCH is a paired, scoped write and publishes the committed Room", .timeLimit(.minutes(1)))
    func pairedNativeRoomMessagePins() async throws {
        let db = try DatabaseService(path: ":memory:")
        let room = Room(
            id: "room-a", threadId: "room-thread", name: "Fixture", memberIds: [],
            defaultResponder: .init(kind: "mentions"), bulletin: "", unread: false, createdAt: 1
        )
        try await db.insertNativeRoom(room)
        try await db.saveNativeRoomMessage(.init(
            id: "mine", threadId: room.threadId, role: "user", content: "Own message", createdAt: 1
        ), roomId: room.id)
        try await db.saveNativeRoomMessage(.init(
            id: "replacement", threadId: room.threadId, role: "assistant", content: "New reply", createdAt: 2
        ), roomId: room.id)
        try await db.upsertThread(.init(id: "foreign-thread", title: "Foreign"))
        try await db.insertMessage(.init(id: "foreign", threadId: "foreign-thread", role: "user", content: "Foreign message"))
        var legacy = room
        legacy.id = "legacy-room"
        legacy.threadId = "foreign-thread"
        legacy.supportsScopedMessagePins = true
        try await db.upsertRoom(.init(
            id: legacy.id, name: legacy.name, threadId: legacy.threadId, createdAt: 1,
            rawJSON: String(decoding: try JSONEncoder().encode(legacy), as: UTF8.self)
        ))

        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code)
        let harness = ClientHarness(server: server)
        defer { harness.close() }
        let paired = try await CompanionClient.pair(
            connection: harness.connection, credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName, session: harness.session
        )
        let client = harness.client(token: paired.token)
        let headers = ["Authorization": "Bearer \(paired.token)"]
        func request(_ body: String, roomID: String = "room-a") -> CompanionHTTPRequest {
            .init(method: "PATCH", path: "/api/groups/\(roomID)/message-pin", headers: headers, jsonString: body)
        }
        let pin = #"{"threadId":"room-thread","pinnedMessageId":"mine","expectedPinnedMessageId":null}"#
        #expect(await server.handleRequest(request(pin)).statusCode == 404)
        #expect(try await client.fleet(messages: 0).groups.allSatisfy { $0.supportsScopedMessagePins != true })
        let broker = NativeCompanionChat(database: db, stop: { _, _ in
            Issue.record("A pin must never stop a turn")
        }, send: { _, _, _, _ in
            Issue.record("A pin must never launch a turn")
            return AsyncStream { $0.finish() }
        })
        #expect(await server.bindPairedChat(broker, for: db))
        let fleet = try await client.fleet(messages: 1)
        #expect(fleet.groups.first { $0.id == room.id }?.supportsScopedMessagePins == true)
        #expect(fleet.groups.first { $0.id == legacy.id }?.supportsScopedMessagePins == nil)
        #expect(await server.handleRequest(.init(
            method: "PATCH", path: "/api/groups/room-a/message-pin", jsonString: pin
        )).statusCode == 401)
        for invalid in [
            #"{"threadId":"room-thread","pinnedMessageId":null}"#,
            #"{"threadId":"room-thread","pinnedMessageId":null,"expectedPinnedMessageId":null}"#,
            #"{"threadId":"room-thread","pinnedMessageId":"mine","expectedPinnedMessageId":null,"name":"overwrite Room"}"#
        ] {
            #expect(await server.handleRequest(request(invalid)).statusCode == 400)
        }
        #expect(await server.handleRequest(request(
            #"{"threadId":"foreign-thread","pinnedMessageId":"foreign","expectedPinnedMessageId":null}"#
        )).statusCode == 409)
        #expect(await server.handleRequest(request(
            #"{"threadId":"room-thread","pinnedMessageId":"foreign","expectedPinnedMessageId":null}"#
        )).statusCode == 404)
        #expect(await server.handleRequest(request(
            #"{"threadId":"foreign-thread","pinnedMessageId":"foreign","expectedPinnedMessageId":null}"#, roomID: legacy.id
        )).statusCode == 404)

        var frames = await server.subscribeSSE(deviceId: paired.device.id).makeAsyncIterator()
        _ = await frames.next() // hello
        func readRoom(_ encoded: String?) throws -> Room {
            let raw = try #require(encoded)
            var parser = SSEParser()
            let event = try #require(raw.components(separatedBy: "\n").compactMap { parser.line($0) }.first)
            guard case let .room(group) = try JSONDecoder().decode(Frame.self, from: Data(event.data.utf8))
            else { throw SocketFixtureError.unexpectedFrame }
            return group
        }
        try await client.setRoomMessagePin(id: room.id, threadId: room.threadId, pinnedMessageId: "mine", expectedPinnedMessageId: nil)
        let pinned = try readRoom(await frames.next())
        #expect(pinned.threadId == room.threadId)
        #expect(pinned.pinnedMessageId == "mine")
        try await db.setNativeRoomMessagePin(
            roomId: room.id, threadId: room.threadId, pinnedMessageId: "replacement", expectedPinnedMessageId: "mine"
        )
        let replacement = try readRoom(await frames.next())
        #expect(replacement.pinnedMessageId == "replacement")
        try await db.changeNativeRoomOrganization(replacement, change: .rename("Design Review"))
        let renamed = try readRoom(await frames.next())
        #expect(renamed.name == "Design Review")
        #expect(renamed.pinnedMessageId == "replacement")
        try await db.changeNativeRoomOrganization(renamed, change: .section("Launch"))
        let moved = try readRoom(await frames.next())
        #expect(moved.section == "Launch")
        #expect(moved.name == "Design Review")
        #expect(moved.pinnedMessageId == "replacement")
        #expect(await server.handleRequest(request(
            #"{"threadId":"room-thread","pinnedMessageId":null,"expectedPinnedMessageId":"mine"}"#
        )).statusCode == 409)
        try await client.setRoomMessagePin(id: room.id, threadId: room.threadId, pinnedMessageId: nil, expectedPinnedMessageId: "replacement")
        let unpinned = try readRoom(await frames.next())
        #expect(unpinned.pinnedMessageId == nil)
        #expect(unpinned.name == "Design Review")
        #expect(unpinned.section == "Launch")
        #expect(await server.revokeDevice(id: paired.device.id))
        #expect(await server.handleRequest(request(pin)).statusCode == 401)
        #expect(try await db.loadNativeRoom(id: room.id)?.pinnedMessageId == nil)
    }

    @Test("Native bot pins require a current pairing, current message and unchanged prior pin", .timeLimit(.minutes(1)))
    func pairedNativeBotMessagePins() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(.init(id: "thread-a", title: "Main", botId: "bot-a"))
        try await db.upsertThread(.init(id: "other", title: "Retained", botId: "bot-a"))
        try await db.insertMessage(.init(id: "line", threadId: "thread-a", role: "user", content: "Remember this", createdAt: 1))
        try await db.insertMessage(.init(id: "reply", threadId: "thread-a", role: "assistant", content: "A reply", createdAt: 2))
        try await db.insertMessage(.init(id: "foreign", threadId: "other", role: "user", content: "Unrelated", createdAt: 3))

        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code)
        let harness = ClientHarness(server: server)
        defer { harness.close() }
        let paired = try await CompanionClient.pair(
            connection: harness.connection, credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName, session: harness.session
        )
        let client = harness.client(token: paired.token)
        let headers = ["Authorization": "Bearer \(paired.token)"]
        let route = "/api/bots/bot-a/message-pin"
        func request(_ body: String, path: String = "/api/bots/bot-a/message-pin") -> CompanionHTTPRequest {
            .init(method: "PATCH", path: path, headers: headers, jsonString: body)
        }
        let pin = #"{"threadId":"thread-a","pinnedMessageId":"line","expectedPinnedMessageId":null}"#
        #expect(await server.handleRequest(request(pin)).statusCode == 404)
        #expect(try await client.fleet(messages: 0).bots.first?.supportsScopedMessagePins == nil)
        let broker = NativeCompanionChat(database: db, stop: { _, _ in
            Issue.record("Pinning must never stop a turn")
        }, send: { _, _, _, _ in
            Issue.record("Pinning must never start a turn")
            return AsyncStream { $0.finish() }
        })
        #expect(await server.bindPairedChat(broker, for: db))
        let initial = try await client.fleet(messages: 2)
        #expect(initial.bots.first?.supportsScopedMessagePins == true)
        #expect(await server.handleRequest(.init(method: "PATCH", path: route, jsonString: pin)).statusCode == 401)
        #expect(await server.handleRequest(request(pin, path: "/api/bots/missing/message-pin")).statusCode == 404)
        for invalid in [
            #"{"threadId":"thread-a","pinnedMessageId":"line"}"#,
            #"{"threadId":"thread-a","pinnedMessageId":null,"expectedPinnedMessageId":null}"#,
            #"{"threadId":"thread-a","pinnedMessageId":"line","expectedPinnedMessageId":null,"name":"Unrelated"}"#
        ] {
            #expect(await server.handleRequest(request(invalid)).statusCode == 400)
        }
        #expect(await server.handleRequest(request(
            #"{"threadId":"other","pinnedMessageId":"foreign","expectedPinnedMessageId":null}"#
        )).statusCode == 409)
        #expect(await server.handleRequest(request(
            #"{"threadId":"thread-a","pinnedMessageId":"foreign","expectedPinnedMessageId":null}"#
        )).statusCode == 404)

        var state = CompanionState()
        state.hydrate(initial)
        state.streaming["thread-a"] = "Live reply"
        var frames = await server.subscribeSSE(deviceId: paired.device.id).makeAsyncIterator()
        _ = await frames.next() // hello
        func profileFrame(_ raw: String?) throws -> Frame {
            let line = try #require(raw)
            var parser = SSEParser()
            let event = try #require(line.components(separatedBy: "\n").compactMap { parser.line($0) }.first)
            let frame = try JSONDecoder().decode(Frame.self, from: Data(event.data.utf8))
            guard case .runtime(let update) = frame, update.type == RuntimeEvent.nativeBotProfileChanged,
                  update.nativeBotProfile?.id == "bot-a" else { throw SocketFixtureError.unexpectedFrame }
            return frame
        }
        try await client.setBotMessagePin(id: "bot-a", threadId: "thread-a", pinnedMessageId: "line", expectedPinnedMessageId: nil)
        state.apply(try profileFrame(await frames.next()))
        #expect(state.bot("bot-a")?.pinnedMessageId == "line")
        try await db.setNativeBotMessagePin(
            botId: "bot-a", threadId: "thread-a", pinnedMessageId: "reply", expectedPinnedMessageId: "line"
        )
        state.apply(try profileFrame(await frames.next()))
        #expect(state.bot("bot-a")?.pinnedMessageId == "reply")

        // A Mac edit must reach a paired phone, and its read receipt can
        // clear only the matching main conversation through the same stream.
        let current = try #require(state.bot("bot-a"))
        _ = try await db.changeNativeBotOrganization(current, patch: .markUnread)
        state.apply(try profileFrame(await frames.next()))
        #expect(state.bot("bot-a")?.unread == true)
        let readPath = "/api/bots/bot-a/read"
        let readBody = #"{"threadId":"thread-a"}"#
        func readRequest(_ body: String) -> CompanionHTTPRequest {
            .init(method: "POST", path: readPath, headers: headers, jsonString: body)
        }
        #expect(await server.handleRequest(.init(method: "POST", path: readPath, jsonString: readBody)).statusCode == 401)
        #expect(await server.handleRequest(readRequest(#"{"threadId":"other"}"#)).statusCode == 409)
        #expect(await server.handleRequest(readRequest(#"{"threadId":"thread-a","hidden":true}"#)).statusCode == 400)
        #expect(await server.handleRequest(readRequest("{}")).statusCode == 400)
        let revoked = NativeBotProfileAuthorization()
        revoked.invalidate()
        await #expect(throws: NativeBotProfileAuthorization.Revoked.self) {
            try await db.markPairedNativeBotRead(botId: "bot-a", threadId: "thread-a", authorization: revoked)
        }
        do {
            try await client.markRead(botId: "../bot-a", nativeThreadId: "thread-a")
            Issue.record("An invalid bot cannot be used as a URL path")
        } catch APIError.badURL {}
        #expect(try await client.fleet(messages: 0).bots.first?.unread == true)
        try await client.markRead(botId: "bot-a", nativeThreadId: "thread-a")
        state.apply(try profileFrame(await frames.next()))
        #expect(state.bot("bot-a")?.unread == false)
        #expect(state.bot("bot-a")?.pinnedMessageId == "reply")
        try await client.markRead(botId: "bot-a", nativeThreadId: "thread-a")
        #expect(await server.handleRequest(request(
            #"{"threadId":"thread-a","pinnedMessageId":null,"expectedPinnedMessageId":"line"}"#
        )).statusCode == 409)
        #expect(try await client.fleet(messages: 0).bots.first?.pinnedMessageId == "reply")
        try await client.setBotMessagePin(id: "bot-a", threadId: "thread-a", pinnedMessageId: nil, expectedPinnedMessageId: "reply")
        state.apply(try profileFrame(await frames.next()))
        #expect(state.bot("bot-a")?.pinnedMessageId == nil)
        #expect(state.streaming["thread-a"] == "Live reply")
        #expect(await server.revokeDevice(id: paired.device.id))
        #expect(await server.handleRequest(request(pin)).statusCode == 401)
        #expect(await server.handleRequest(readRequest(readBody)).statusCode == 401)
        let saved = try #require(try await db.loadBot(id: "bot-a"))
        #expect(try JSONDecoder().decode(Bot.self, from: Data(saved.rawJSON.utf8)).pinnedMessageId == nil)
    }

    @Test("Paired and desktop profile edits preserve a working turn and retained conversation", .timeLimit(.minutes(1)))
    func pairedNativeBotProfile() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(.init(id: "thread-a", title: "Main", botId: "bot-a"))
        try await db.upsertThread(.init(id: "thread-task", title: "Checklist", botId: "bot-a"))
        let driver = PairedTurnFixture(database: db)
        let broker = NativeCompanionChat(database: db, stop: { threadId, messageId in
            await driver.stop(threadId: threadId, messageId: messageId)
        }, send: { _, threadId, text, messageId in
            try await driver.start(threadId: threadId, roomId: nil, text: text, messageId: messageId)
        })
        let server = await NativeCompanionServer.withPairedChat(database: db, pairingCode: PairingFixture.code, nativeChat: broker)
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let port = try #require(try await server.startListening(port: 0))
        do {
            let connection = Connection(name: "Profile Fixture", host: "127.0.0.1", port: Int(port))
            let paired = try await CompanionClient.pair(
                connection: connection, credential: PairingFixture.code,
                deviceName: PairingFixture.deviceName, session: session
            )
            let client = CompanionClient(connection: connection, token: paired.token, session: session)
            let cold = try await Self.readSocketFrames(client: client, since: nil, count: 1)
            guard case .hello(let cursor, false) = cold[0].frame else { throw SocketFixtureError.unexpectedFrame }
            _ = try await client.send(
                text: "Profile test turn", toBot: "bot-a", threadId: "thread-a", idempotencyKey: "profile-turn"
            )
            let initial = try await Self.readSocketFrames(client: client, since: cursor, count: 3)
            let fleet = try await client.fleet(messages: 1)
            #expect(fleet.supportsNativeBotProfile)
            #expect(fleet.bots.first?.busy == true)
            var state = CompanionState()
            state.hydrate(fleet)
            state.viewThread(botId: "bot-a", threadId: "thread-task")
            state.rememberPendingQueued(threadId: "thread-task", queueId: "unsent", text: "Unsent draft")
            state.streaming["thread-a"] = "Live reply"
            let hydrateToken = state.hydrationToken

            var macProfiles = await db.nativeBotProfileChanges().makeAsyncIterator()
            let updated = try await client.updateNativeDisplayProfile(botId: "bot-a", patch: BotProfilePatch(
                name: "Atlas", title: "", description: "Reads the checklist", notifications: true, avatarCrop: .tvface
            ))
            #expect(updated.name == "Atlas")
            #expect(updated.title.isEmpty)
            #expect(updated.notifications)
            #expect(updated.avatarCrop == .tvface)
            #expect(updated.modelSelection == fleet.bots.first?.modelSelection)
            let macProfile = await macProfiles.next()
            #expect(macProfile?.name == "Atlas")
            #expect(macProfile?.avatarCrop == .tvface)

            let streamId = try #require(cursor.split(separator: ":").first)
            let afterTurn = "\(streamId):\(try #require(initial.last?.seq))"
            let first = try await Self.readSocketFrames(client: client, since: afterTurn, count: 2)
            guard case .runtime(let frame) = first[1].frame else { throw SocketFixtureError.unexpectedFrame }
            #expect(frame.type == RuntimeEvent.nativeBotProfileChanged)
            #expect(frame.nativeBotProfile?.id == "bot-a")
            #expect(frame.nativeBotProfile?.avatarCrop == .tvface)
            state.apply(first[1])
            #expect(state.bot("bot-a")?.description == "Reads the checklist")
            #expect(state.bot("bot-a")?.avatarCrop == .tvface)
            #expect(state.bot("bot-a")?.busy == true)
            #expect(state.viewedThreadId == "thread-task")
            #expect(state.pendingQueued["thread-task"]?.map(\.queueId) == ["unsent"])
            #expect(state.transcript(forThread: "thread-a").map(\.id) == ["profile-turn"])
            #expect(state.streaming["thread-a"] == "Live reply")
            let acceptedStaleSnapshot = state.hydrate(fleet, ifUnchangedSince: hydrateToken)
            #expect(!acceptedStaleSnapshot)
            #expect(await driver.started.count == 1)
            #expect(await driver.stopped.isEmpty)

            let restored = try await client.updateNativeDisplayProfile(botId: "bot-a", patch: .init(avatarCrop: .mascot))
            #expect(restored.avatarCrop == .mascot)
            let afterAvatar = "\(streamId):\(try #require(first[1].seq))"
            let avatarFrames = try await Self.readSocketFrames(client: client, since: afterAvatar, count: 2)
            state.apply(avatarFrames[1])
            #expect(state.bot("bot-a")?.avatarCrop == .mascot)
            #expect(state.bot("bot-a")?.busy == true)

            try await db.updateDesktopBotProfile(id: "bot-a", patch: BotProfilePatch(name: "Atlas Mac"))
            let afterPhone = "\(streamId):\(try #require(avatarFrames[1].seq))"
            let second = try await Self.readSocketFrames(client: client, since: afterPhone, count: 2)
            state.apply(second[1])
            #expect(state.bot("bot-a")?.name == "Atlas Mac")
            #expect(state.bot("bot-a")?.notifications == true)
            #expect(state.bot("bot-a")?.avatarCrop == .mascot)
            #expect(try await client.fleet(messages: 0).bots.first?.name == "Atlas Mac")
            let saved = try #require(try await db.loadBot(id: "bot-a"))
            let raw = try #require(try JSONSerialization.jsonObject(with: Data(saved.rawJSON.utf8)) as? [String: Any])
            #expect(raw["avatarCrop"] as? String == "mascot")
            #expect(raw["futureProfileSetting"] as? String == "fixture-value")
            #expect(await server.revokeDevice(id: paired.device.id))
            let revoked = await #expect(throws: APIError.self) {
                try await client.updateNativeDisplayProfile(botId: "bot-a", patch: BotProfilePatch(name: "Revoked"))
            }
            #expect(revoked?.isUnauthorized == true)
            #expect(try await db.loadBot(id: "bot-a")?.name == "Atlas Mac")
        } catch {
            await driver.finish()
            await server.stopListening()
            throw error
        }
        await driver.finish()
        await server.stopListening()
    }

    @Test("Native profile PATCH fails closed for legacy, malformed, foreign, and revoked writes")
    func refusesNativeBotProfileWrites() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(.init(id: "thread-a", title: "Main", botId: "bot-a"))
        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code)
        let harness = ClientHarness(server: server)
        defer { harness.close() }
        let paired = try await CompanionClient.pair(
            connection: harness.connection, credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName, session: harness.session
        )
        let client = harness.client(token: paired.token)
        #expect(try await client.fleet(messages: 0).supportsNativeBotProfile == false)
        let headers = ["Authorization": "Bearer \(paired.token)"]
        let path = "/api/bots/bot-a/profile"
        let edit = CompanionHTTPRequest(method: "PATCH", path: path, headers: headers, jsonString: #"{"name":"Changed"}"#)
        #expect(await server.handleRequest(edit).statusCode == 404)

        let broker = NativeCompanionChat(database: db, stop: { _, _ in
            Issue.record("A profile edit must never stop a turn")
        }, send: { _, _, _, _ in
            Issue.record("A profile edit must never start a turn")
            return AsyncStream { $0.finish() }
        })
        #expect(await server.bindPairedChat(broker, for: db))
        #expect(try await client.chatCapabilities().supportsNativeBotProfile)
        #expect(await server.handleRequest(.init(method: "PATCH", path: path, jsonString: #"{"name":"Changed"}"#)).statusCode == 401)
        let before = try #require(try await db.loadBot(id: "bot-a"))
        for body in [
            "{}", "[]", #"{"name":null}"#, #"{"name":"  "}"#, #"{"notifications":1}"#,
            #"{"name":"Changed","off":true}"#, #"{"modelSelection":{"instanceId":"claude","model":"sonnet"}}"#,
            #"{"description":{"text":"Changed"}}"#,
            #"{"name":"Changed","avatarCrop":"circle"}"#, #"{"name":"Changed","avatarCrop":"rounded"}"#,
            #"{"name":"Changed","avatarCrop":"square"}"#, #"{"name":"Changed","avatarCrop":"future-style"}"#,
            #"{"name":"Changed","avatarCrop":"Mascot"}"#, #"{"name":"Changed","avatarCrop":null}"#,
            #"{"name":"Changed","avatarCrop":7}"#,
            #"{"name":"Changed","avatarCrop":"tvface","avatarUrl":"/api/avatars/fixture.png"}"#,
            #"{"name":"Changed","avatarCrop":"mascot","avatarUrl":null}"#,
            #"{"name":"Changed","avatarCrop":"tvface","unknownSetting":true}"#,
            #"{"name":"Changed","avatarCrop":"tvface","credential":"fixture-only"}"#
        ] {
            let response = await server.handleRequest(.init(method: "PATCH", path: path, headers: headers, jsonString: body))
            #expect(response.statusCode == 400)
        }
        #expect(try await db.loadBot(id: "bot-a")?.rawJSON == before.rawJSON)
        #expect(await server.handleRequest(.init(
            method: "PATCH", path: "/api/bots/bot-a%2Fother/profile", headers: headers, jsonString: #"{"name":"Changed"}"#
        )).statusCode == 404)
        try await db.upsertThread(.init(id: "thread-a", title: "Foreign", botId: "other-bot"))
        #expect(await server.handleRequest(edit).statusCode == 404)
        try await db.upsertThread(.init(id: "thread-a", title: "Main", botId: "bot-a"))

        let authorization = NativeBotProfileAuthorization()
        #expect(!authorization.revoke(ifPersisted: { false }))
        let valid = try await db.updatePairedBotProfile(
            id: "bot-a", patch: BotProfilePatch(title: "After Refused Revoke"), authorization: authorization
        )
        #expect(valid.title == "After Refused Revoke")
        #expect(authorization.revoke(ifPersisted: { true }))
        await #expect(throws: NativeBotProfileAuthorization.Revoked.self) {
            try await db.updatePairedBotProfile(id: "bot-a", patch: BotProfilePatch(name: "Late"), authorization: authorization)
        }
        #expect(try await db.loadBot(id: "bot-a")?.name == "Ava")

        let distinctThread = "thread-\u{00E9}"
        let aliasedThread = distinctThread.decomposedStringWithCanonicalMapping
        let record = try #require(try await db.loadBot(id: "bot-a"))
        try await db.upsertBot(.init(
            id: record.id, name: record.name, threadId: distinctThread, createdAt: record.createdAt,
            rawJSON: record.rawJSON.replacingOccurrences(of: "thread-a", with: aliasedThread)
        ))
        try await db.upsertThread(.init(id: aliasedThread, title: "Alias", botId: "bot-a"))
        #expect(await server.handleRequest(edit).statusCode == 404)
        #expect(try await db.loadBot(id: "bot-a")?.name == "Ava")
    }

    @Test("An old Phone listener cannot authorize a profile write after restart", .timeLimit(.minutes(1)))
    func nativeProfileWriteRequiresTheAcceptingListener() async throws {
        let db = try DatabaseService(path: ":memory:")
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(.init(id: "thread-a", title: "Main", botId: "bot-a"))
        let broker = NativeCompanionChat(database: db, stop: { _, _ in }, send: { _, _, _, _ in
            AsyncStream { $0.finish() }
        })
        let server = await NativeCompanionServer.withPairedChat(database: db, pairingCode: PairingFixture.code, nativeChat: broker)
        let harness = ClientHarness(server: server)
        defer { harness.close() }
        let pairing = try await CompanionClient.pair(
            connection: harness.connection, credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName, session: harness.session
        )
        let headers = ["Authorization": "Bearer \(pairing.token)"]
        func edit(_ body: String) -> CompanionHTTPRequest {
            CompanionHTTPRequest(method: "PATCH", path: "/api/bots/bot-a/profile", headers: headers, jsonString: body)
        }

        do {
            _ = try await server.startListening(port: 0)
            let first = try #require(await server.activeListenerGeneration)
            let initial = await server.handleRequest(edit(#"{"name":"First Listener"}"#), acceptedByListener: first)
            #expect(initial.statusCode == 200)

            await server.stopListening()
            let lateEdit = edit(#"{"name":"Late Edit"}"#)
            let stopped = await server.handleRequest(lateEdit, acceptedByListener: first)
            #expect(stopped.statusCode == 503)
            #expect(try await db.loadBot(id: "bot-a")?.name == "First Listener")
            let direct = await server.handleRequest(edit(#"{"title":"In-process fixture"}"#))
            #expect(direct.statusCode == 200)

            _ = try await server.startListening(port: 0)
            let second = try #require(await server.activeListenerGeneration)
            #expect(second != first)
            let restarted = await server.handleRequest(lateEdit, acceptedByListener: first)
            #expect(restarted.statusCode == 503)
            #expect(try await db.loadBot(id: "bot-a")?.name == "First Listener")
            let fresh = await server.handleRequest(edit(#"{"name":"Second Listener"}"#), acceptedByListener: second)
            #expect(fresh.statusCode == 200)
            #expect(try await db.loadBot(id: "bot-a")?.name == "Second Listener")
            #expect(await server.revokeDevice(id: pairing.device.id))
            let revoked = await server.handleRequest(lateEdit, acceptedByListener: second)
            #expect(revoked.statusCode == 401)
            #expect(try await db.loadBot(id: "bot-a")?.name == "Second Listener")
        } catch {
            await server.stopListening()
            throw error
        }
        await server.stopListening()
    }

    private static func insertMainBot(into db: DatabaseService) async throws {
        let rawBot = #"""
        {"id":"bot-a","threadId":"thread-a","name":"Ava","title":"Assistant","description":"",
        "notifications":false,"color":"#3366ff","unread":false,
        "modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1,
        "futureProfileSetting":"fixture-value"}
        """#
        try await db.upsertBot(StoredBotRecord(
            id: "bot-a", name: "Ava", threadId: "thread-a", createdAt: 1, rawJSON: rawBot
        ))
    }

    @Test("Paired attachment reads require the exact owned message and live authorization")
    func pairedPhoneReadsOnlyScopedMessageFiles() async throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: directory) }
        let db = try DatabaseService(path: directory.appendingPathComponent("fixture.sqlite").path)
        try await Self.insertMainBot(into: db)
        for id in ["thread-a", "thread-retained"] {
            try await db.upsertThread(.init(id: id, title: id, botId: "bot-a"))
        }
        try await db.upsertThread(.init(id: "thread-orphan", title: "Orphan"))
        let bytes = Data("Fixture attachment".utf8)
        let store = NativeMacChatAttachmentStore(directory: directory.appendingPathComponent("attachments"))
        let batch = try await store.save([PendingChatAttachment(name: "report.txt", mime: "text/plain", data: bytes)])
        let file = try #require(batch.attachments.first)
        let filename = URL(fileURLWithPath: file.path).lastPathComponent
        let prompt = ChatAttachments.composeMessage(text: "Read this", attachments: [file])
        let previous = ChatAttachments.composeMessage(
            text: "On the retained thread", attachments: [.init(kind: .file, path: "/api/attachments/\(filename)")]
        )
        for row in [
            MessageRecord(id: "owned", threadId: "thread-a", role: "user", content: prompt),
            MessageRecord(id: "retained", threadId: "thread-retained", role: "assistant", content: previous),
            MessageRecord(id: "orphan", threadId: "thread-orphan", role: "user", content: prompt),
            MessageRecord(id: "system", threadId: "thread-a", role: "system", content: prompt),
            MessageRecord(id: "activity", threadId: "thread-a", role: "assistant", kind: "activity", content: prompt),
            MessageRecord(id: "comment", threadId: "thread-a", role: "assistant", content: "<!--\n\n\(prompt)\n\n-->"),
            MessageRecord(id: "example", threadId: "thread-a", role: "assistant", content: "```\n\n\(prompt)\n\n```"),
            MessageRecord(id: "foreign", threadId: "thread-a", role: "assistant", content: ChatAttachments.composeMessage(
                text: "The former server", attachments: [.init(kind: .file, path: "/fixture/old/attachments/\(filename)")]
            )),
            MessageRecord(id: "plain", threadId: "thread-a", role: "assistant", content: "File: \(file.path)")
        ] {
            try await db.insertMessage(row)
        }

        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code)
        let harness = ClientHarness(server: server)
        defer { harness.close() }
        let paired = try await CompanionClient.pair(
            connection: harness.connection, credential: PairingFixture.code,
            deviceName: PairingFixture.deviceName, session: harness.session
        )
        let headers = ["Authorization": "Bearer \(paired.token)"]
        func path(_ thread: String, _ message: String, _ name: String) -> String {
            "/api/threads/\(thread)/messages/\(message)/attachments/\(name)"
        }
        let ownedPath = path("thread-a", "owned", filename)
        #expect(await server.handleRequest(.init(method: "GET", path: ownedPath)).statusCode == 401)
        let owned = await server.handleRequest(.init(method: "GET", path: ownedPath, headers: headers))
        #expect(owned.statusCode == 200)
        #expect(owned.body == bytes)
        #expect(owned.headers["Content-Type"] == "text/plain")
        #expect(owned.headers["Content-Length"] == String(bytes.count))
        #expect(owned.headers["Content-Disposition"] == "attachment; filename=\"\(filename)\"")
        #expect(owned.headers["Cache-Control"] == "private, no-store")
        #expect(owned.headers["X-Content-Type-Options"] == "nosniff")
        let retained = await server.handleRequest(.init(
            method: "GET", path: path("thread-retained", "retained", filename), headers: headers
        ))
        #expect(retained.statusCode == 200 && retained.body == bytes)

        let deniedPaths = [
            path("thread-retained", "owned", filename), path("thread-orphan", "orphan", filename),
            path("thread-a", "system", filename), path("thread-a", "activity", filename),
            path("thread-a", "comment", filename), path("thread-a", "example", filename),
            path("thread-a", "foreign", filename), path("thread-a", "plain", filename),
            path("thread-a", "owned", "%2e%2e%2f\(filename)"), path("thread-a", "owned", filename.uppercased()),
            ownedPath + "?path=/api/attachments/\(filename)"
        ]
        for denied in deniedPaths {
            #expect(await server.handleRequest(.init(method: "GET", path: denied, headers: headers)).statusCode == 404)
        }
        #expect(await server.handleRequest(.init(method: "HEAD", path: ownedPath, headers: headers)).statusCode == 404)
        #expect(await server.revokeDevice(id: paired.device.id))
        #expect(await server.handleRequest(.init(method: "GET", path: ownedPath, headers: headers)).statusCode == 401)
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

        let archivedTask = try await db.setDesktopThreadArchived(
            botId: "bot-a", threadId: threadId, expectedArchivedAt: nil, archived: true,
            now: Date(timeIntervalSince1970: 1_800_000_000)
        )
        #expect(archivedTask.archivedAt != nil)
        let archivedMarkdown = try await client.export(threadId: threadId, format: "markdown")
        #expect(archivedMarkdown.filename == markdownExport.filename)
        #expect(archivedMarkdown.data == markdownExport.data)
        let archivedJSON = try await client.export(threadId: threadId, format: "json")
        #expect(archivedJSON.filename == jsonExport.filename)
        let archivedDocument = try #require(JSONSerialization.jsonObject(with: archivedJSON.data) as? [String: Any])
        #expect(archivedDocument["threadId"] as? String == threadId)
        let archivedMessages = try #require(archivedDocument["messages"] as? [[String: Any]])
        #expect(archivedMessages.compactMap { $0["id"] as? String } == expectedMessages.map(\.id))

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

        // A foreground reservation now fences new paired admissions until
        // its approval scope retires. The pinned target must stay intact.
        do {
            _ = try await broker.submit(destination, text: "Fixture", requestID: "busy", deviceID: "fixture-device")
            Issue.record("A paired admission replaced the foreground owner")
        } catch NativeCompanionChat.Failure.busy {}
        #expect(await broker.stopTarget(for: destination) == pinned)
        foreground.finish(destination, generation: foregroundGeneration, ending: .completed)

        // Exercise the opposite race too. A new foreground registration
        // can arrive after the paired turn reserves its destination.
        let receipt = try await broker.submit(destination, text: "Fixture", requestID: "overlap", deviceID: "fixture-device")
        let overlapping = UUID()
        foreground.begin(destination, generation: overlapping) {
            Issue.record("An ambiguous Stop reached the new foreground owner")
            return true
        }
        #expect(await broker.stopTarget(for: destination) == nil)
        #expect(await !broker.interrupt(destination, target: pinned))
        #expect(await !broker.interrupt(destination, target: .foreground(overlapping)))
        #expect(await driver.stopped.isEmpty)

        foreground.finish(destination, generation: overlapping, ending: .completed)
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
        let broker = NativeCompanionChat(database: db, roomTurns: .init(send: { room, text, messageId in
            try await driver.start(threadId: room.threadId, roomId: room.id, text: text, messageId: messageId)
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

    @Test("Paired text file send saves one exact attachment and replays its durable receipt")
    func pairedNativeTextFileSendAndReplay() async throws {
        let directory = try Self.makeTextFileDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("fixture.sqlite")
        let devicesURL = directory.appendingPathComponent("devices.json")
        let db = try DatabaseService(path: databaseURL.path)
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(.init(id: "thread-a", title: "Main", botId: "bot-a"))
        let driver = PairedTextFileDriver(database: db)
        let server = NativeCompanionServer(database: db, deviceStoreURL: devicesURL, pairingCode: PairingFixture.code)
        let broker = await driver.makeBroker()
        try #require(await server.bindPairedChat(broker, for: db))
        let device = try await Self.pairTextFileDevice(server)
        await server.openPairingWindow(code: PairingFixture.code)
        let otherDevice = try await Self.pairTextFileDevice(server, name: "Fixture iPad")

        let capabilities = await server.handleRequest(.init(method: "GET", path: "/api/bots?messages=0", headers: device.headers))
        #expect(capabilities.statusCode == 200)
        let fleet = try JSONDecoder().decode(PairedTextFileCapabilities.self, from: capabilities.body)
        #expect(fleet.nativeChatTextOnly == true)
        #expect(fleet.supportsNativeTextFileSend == true)
        let readOnly = NativeCompanionServer(database: db, deviceStoreURL: devicesURL)
        let readOnlyCapabilities = await readOnly.handleRequest(.init(
            method: "GET", path: "/api/bots?messages=0", headers: device.headers
        ))
        #expect(readOnlyCapabilities.statusCode == 200)
        #expect(try JSONDecoder().decode(PairedTextFileCapabilities.self, from: readOnlyCapabilities.body)
            .supportsNativeTextFileSend == nil)

        let prefix = Data("Café\r\n\t🧪\n".utf8)
        let bytes = prefix + Data(repeating: 0x61, count: 131_072 - prefix.count)
        let body = try Self.textFileBody(bytes: bytes)
        let busy = try Self.textFileBody(bytes: bytes, requestID: "busy-file")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let port = try #require(try await server.startListening(port: 0))
        let first: (status: Int, data: Data)
        do {
            first = try await Self.postChatFixture(
                session, port: port, token: device.token, path: Self.textFilePath,
                body: String(decoding: body, as: UTF8.self)
            )
            try #require(first.status == 200)
            #expect(await Self.postTextFile(server, body: busy, headers: device.headers).statusCode == 409)
        } catch {
            await server.stopListening()
            await driver.finish()
            throw error
        }
        await server.stopListening()
        await driver.finish()
        let receipt = try JSONDecoder().decode(PairedTextFileReceipt.self, from: first.data)
        #expect(receipt == .init(threadId: "thread-a", messageId: "file-request", textFileBytes: bytes.count))
        let prompt = try #require(try await db.loadMessage(id: receipt.messageId))
        #expect(NativePairedPromptOwner.recordedKey(in: prompt) != nil)
        let split = ChatAttachments.split(prompt.content)
        #expect(split.display == "Review the attachment" && split.images.isEmpty && split.files.count == 1)
        let file = URL(fileURLWithPath: try #require(split.files.first))
        #expect(file.pathExtension == "txt")
        #expect(UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil)
        #expect(prompt.content == ChatAttachments.composeMessage(
            text: "Review the attachment", attachments: [.init(kind: .file, path: file.path)]
        ))
        #expect(await driver.prompts == [prompt.content])

        // Reopen both durable stores with a fresh broker, without seeding a device or receipt.
        let reopened = try DatabaseService(path: databaseURL.path)
        let replayDriver = PairedTextFileDriver(database: reopened)
        let restarted = NativeCompanionServer(database: reopened, deviceStoreURL: devicesURL)
        let replayBroker = await replayDriver.makeBroker()
        try #require(await restarted.bindPairedChat(replayBroker, for: reopened))
        let replay = await Self.postTextFile(restarted, body: body, headers: device.headers)
        #expect(replay.statusCode == 200)
        #expect(try JSONDecoder().decode(PairedTextFileReceipt.self, from: replay.body) == receipt)
        let changedText = try Self.textFileBody(bytes: bytes, text: "Other prompt")
        var otherBytes = bytes
        otherBytes[otherBytes.index(before: otherBytes.endIndex)] = 0x62
        let changedFile = try Self.textFileBody(bytes: otherBytes)
        for variant in [changedText, changedFile] {
            #expect(await Self.postTextFile(restarted, body: variant, headers: device.headers).statusCode == 409)
        }
        #expect(await Self.postTextFile(restarted, body: body, headers: otherDevice.headers).statusCode == 409)
        let attachmentPath = "/api/threads/thread-a/messages/\(receipt.messageId)/attachments/\(file.lastPathComponent)"
        let downloaded = await restarted.handleRequest(.init(method: "GET", path: attachmentPath, headers: device.headers))
        #expect(downloaded.statusCode == 200 && downloaded.body == bytes)
        #expect(downloaded.headers["Content-Type"] == "text/plain")
        #expect(await replayDriver.attempts == 0)
        #expect(try await reopened.loadRecentMessages(forThread: "thread-a").messages.map(\.id) == [receipt.messageId])
        #expect(try Self.textFileNames(in: directory) == [file.lastPathComponent])
    }

    @Test("File synchronization leaves SQLite available and a revoked device cannot commit", .timeLimit(.minutes(1)))
    func revocationDuringPairedFilePreparation() async throws {
        let directory = try Self.makeTextFileDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("fixture.sqlite").path
        let db = try DatabaseService(path: path)
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(.init(id: "thread-a", title: "Main", botId: "bot-a"))
        let observer = try DatabaseService(path: path)
        let driver = PairedTextFileDriver(database: db)
        let broker = await driver.makeBroker()
        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code)
        try #require(await server.bindPairedChat(broker, for: db))
        let device = try await Self.pairTextFileDevice(server)
        let body = try Self.textFileBody(bytes: Data("Unpublished".utf8))
        let (gate, release) = AsyncStream<Void>.makeStream()
        await driver.pauseNextFileSync(until: gate)
        async let pending = Self.postTextFile(server, body: body, headers: device.headers)
        defer { release.finish() }
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await driver.staging) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(await driver.staging)
        #expect(try Self.textFileNames(in: directory).count == 1)
        try await db.upsertThread(.init(id: "other-thread", title: "Other", botId: "bot-a"))
        #expect(try await observer.loadThread(id: "other-thread")?.id == "other-thread")
        #expect(try await observer.loadMessage(id: "file-request") == nil)
        #expect(await server.revokeDevice(id: device.id))
        release.finish()
        let response = await pending
        await driver.finish()
        #expect(response.statusCode == 401 || response.statusCode == 503)
        #expect(try await observer.loadMessage(id: "file-request") == nil)
        #expect(await driver.prompts.isEmpty)
        #expect(try Self.textFileNames(in: directory).isEmpty)
    }

    @Test("Blocked file publication leaves no insert and allows an explicit same-ID retry")
    func pairedTextFilePublicationFailure() async throws {
        let directory = try Self.makeTextFileDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try DatabaseService(path: directory.appendingPathComponent("fixture.sqlite").path)
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(.init(id: "thread-a", title: "Main", botId: "bot-a"))
        let driver = PairedTextFileDriver(database: db)
        let broker = await driver.makeBroker()
        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code)
        try #require(await server.bindPairedChat(broker, for: db))
        let device = try await Self.pairTextFileDevice(server)
        let bytes = Data("Save these bytes".utf8)
        let body = try Self.textFileBody(bytes: bytes)
        let blocker = directory.appendingPathComponent("attachments")
        let sentinel = Data("Other file".utf8)
        try sentinel.write(to: blocker, options: .withoutOverwriting)
        let refusal = await Self.postTextFile(server, body: body, headers: device.headers)
        #expect(refusal.statusCode == 409)
        #expect(try Data(contentsOf: blocker) == sentinel)
        #expect(try await db.loadMessage(id: "file-request") == nil)
        #expect(await driver.prompts.isEmpty)
        try FileManager.default.removeItem(at: blocker)
        let retried = await Self.postTextFile(server, body: body, headers: device.headers)
        await driver.finish()
        try #require(retried.statusCode == 200)
        #expect(await driver.attempts == 2)
        let prompt = try #require(try await db.loadMessage(id: "file-request"))
        #expect(await driver.prompts == [prompt.content])
        let file = URL(fileURLWithPath: try #require(ChatAttachments.split(prompt.content).files.first))
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try Self.textFileNames(in: directory) == [file.lastPathComponent])
    }

    @Test("Rejected paired text file submissions leave no attachment or prompt")
    func rejectsNativeTextFileSendsWithoutPersisting() async throws {
        let directory = try Self.makeTextFileDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try DatabaseService(path: directory.appendingPathComponent("fixture.sqlite").path)
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(.init(id: "thread-a", title: "Main", botId: "bot-a"))
        try await db.upsertThread(.init(id: "thread-retained", title: "Retained", botId: "bot-a"))
        let driver = PairedTextFileDriver(database: db)
        let broker = await driver.makeBroker()
        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code)
        try #require(await server.bindPairedChat(broker, for: db))
        let device = try await Self.pairTextFileDevice(server)
        let bytes = Data("Fixture text".utf8)
        let valid = try Self.textFileBody(bytes: bytes)
        #expect(await Self.postTextFile(server, body: valid, headers: [:]).statusCode == 401)
        let malformed = [
            Data("[]".utf8),
            try Self.textFileBody(bytes: Data()),
            try Self.textFileBody(bytes: Data([0xC3, 0x28])),
            try Self.textFileBody(bytes: Data([0x61, 0x00, 0x62])),
            try Self.textFileBody(bytes: bytes, text: " \n\t"),
            try Self.textFileBody(bytes: bytes, threadID: "invalid thread"),
            try Self.textFileBody(bytes: bytes, requestID: "invalid request"),
            try JSONSerialization.data(withJSONObject: [
                "text": "Review the attachment", "threadId": "thread-a", "idempotencyKey": "file-request",
                "textFileBase64": "not base64"
            ]),
        ]
        for body in malformed {
            #expect(await Self.postTextFile(server, body: body, headers: device.headers).statusCode == 400)
        }
        for field in ["filename", "path", "roomId"] {
            var json = try #require(try JSONSerialization.jsonObject(with: valid) as? [String: String])
            json[field] = "unsupported"
            let body = try JSONSerialization.data(withJSONObject: json)
            #expect(await Self.postTextFile(server, body: body, headers: device.headers).statusCode == 400)
        }
        let largeFile = try Self.textFileBody(bytes: Data(repeating: 0x61, count: 131_073))
        let largeBody = valid + Data(repeating: 0x20, count: 245_761 - valid.count)
        for body in [largeFile, largeBody] {
            let response = await Self.postTextFile(server, body: body, headers: device.headers)
            #expect(response.statusCode == 400 || response.statusCode == 413)
        }
        let retained = try Self.textFileBody(bytes: bytes, threadID: "thread-retained")
        #expect(await Self.postTextFile(server, body: retained, headers: device.headers).statusCode == 409)
        let room = await server.handleRequest(.init(
            method: "POST", path: "/api/groups/fixture-room/send-text-file", headers: device.headers, body: valid
        ))
        #expect(room.statusCode == 404)
        #expect(await driver.attempts == 0)

        await driver.failNext()
        #expect(await Self.postTextFile(server, body: valid, headers: device.headers).statusCode == 409)
        #expect(await driver.attempts == 1)
        #expect(await driver.prompts.isEmpty)
        #expect(await broker.generation(for: .bot(id: "bot-a", threadId: "thread-a")) == nil)
        #expect(try Self.textFileNames(in: directory).isEmpty)

        // Suspend the next attempt at the driver boundary before the durable prompt claim.
        let (release, continuation) = AsyncStream<Void>.makeStream()
        await driver.pauseNextAdmission(until: release)
        async let pending = Self.postTextFile(server, body: valid, headers: device.headers)
        let deadline = ContinuousClock.now + .seconds(4)
        while await driver.attempts < 2 && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(await driver.attempts == 2)
        #expect((try? Self.textFileNames(in: directory)) == [])
        #expect(await server.revokeDevice(id: device.id))
        continuation.finish()
        let rejected = await pending
        await driver.finish()
        #expect(rejected.statusCode == 401 || rejected.statusCode == 503)
        #expect(await Self.postTextFile(server, body: valid, headers: device.headers).statusCode == 401)
        #expect(await driver.prompts.isEmpty)
        #expect(try await db.loadRecentMessages(forThread: "thread-a").messages.isEmpty)
        #expect(try await db.loadRecentMessages(forThread: "thread-retained").messages.isEmpty)
        #expect(try Self.textFileNames(in: directory).isEmpty)
    }

    @Test("Replacing the paired listener retires a suspended text file send", .timeLimit(.minutes(1)))
    func replacingListenerRetiresPendingTextFileSend() async throws {
        let directory = try Self.makeTextFileDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = try DatabaseService(path: directory.appendingPathComponent("fixture.sqlite").path)
        try await Self.insertMainBot(into: db)
        try await db.upsertThread(.init(id: "thread-a", title: "Main", botId: "bot-a"))
        let driver = PairedTextFileDriver(database: db)
        let broker = await driver.makeBroker()
        let server = NativeCompanionServer(database: db, pairingCode: PairingFixture.code)
        try #require(await server.bindPairedChat(broker, for: db))
        let device = try await Self.pairTextFileDevice(server)
        let staleBody = try Self.textFileBody(bytes: Data("Old listener file".utf8), requestID: "old-listener")
        let freshBytes = Data("Current listener file".utf8)
        let freshBody = try Self.textFileBody(bytes: freshBytes, requestID: "new-listener")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        do {
            let oldPort = try #require(try await server.startListening(port: 0))
            let oldGeneration = try #require(await server.activeListenerGeneration)
            let (gate, release) = AsyncStream<Void>.makeStream()
            await driver.pauseNextAdmission(until: gate)
            let pending = Task {
                try await Self.postChatFixture(
                    session, port: oldPort, token: device.token, path: Self.textFilePath,
                    body: String(decoding: staleBody, as: UTF8.self)
                )
            }
            defer {
                release.finish()
                pending.cancel()
            }

            let admissionDeadline = ContinuousClock.now + .seconds(4)
            while await driver.attempts == 0 && ContinuousClock.now < admissionDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(await driver.attempts == 1)
            #expect(try Self.textFileNames(in: directory).isEmpty)

            var newPort = try #require(try await server.startListening(port: 0))
            if newPort == oldPort {
                newPort = try #require(try await server.startListening(port: 0))
            }
            try #require(newPort != oldPort)
            #expect(await server.activeListenerGeneration != oldGeneration)
            release.finish()

            // The socket closes without a response for a retired listener generation.
            do {
                _ = try await pending.value
                Issue.record("The retired listener unexpectedly sent a response.")
            } catch let error as URLError {
                #expect(error.code != .timedOut)
            }
            let destination = NativeCompanionChat.Destination.bot(id: "bot-a", threadId: "thread-a")
            let cleanupDeadline = ContinuousClock.now + .seconds(4)
            while await broker.generation(for: destination) != nil && ContinuousClock.now < cleanupDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(await broker.generation(for: destination) == nil)
            #expect(await driver.prompts.isEmpty)
            #expect(try await db.loadRecentMessages(forThread: "thread-a").messages.isEmpty)
            #expect(try Self.textFileNames(in: directory).isEmpty)

            let fresh = try await Self.postChatFixture(
                session, port: newPort, token: device.token, path: Self.textFilePath,
                body: String(decoding: freshBody, as: UTF8.self)
            )
            try #require(fresh.status == 200)
            let receipt = try JSONDecoder().decode(PairedTextFileReceipt.self, from: fresh.data)
            #expect(receipt == .init(threadId: "thread-a", messageId: "new-listener", textFileBytes: freshBytes.count))
            let prompt = try #require(try await db.loadMessage(id: receipt.messageId))
            #expect(await driver.prompts == [prompt.content])
            #expect(try await db.loadRecentMessages(forThread: "thread-a").messages.map(\.id) == [receipt.messageId])
            let file = URL(fileURLWithPath: try #require(ChatAttachments.split(prompt.content).files.first))
            #expect(try Self.textFileNames(in: directory) == [file.lastPathComponent])
            #expect(try Data(contentsOf: file) == freshBytes)
        } catch {
            await server.stopListening()
            await driver.finish()
            throw error
        }
        await server.stopListening()
        await driver.finish()
    }

    @Test("The native text file route requires one exact HTTP body length")
    func pairedNativeTextFileFraming() throws {
        let body = try Self.textFileBody(bytes: Data("Fixture text".utf8))
        let head = "POST \(Self.textFilePath) HTTP/1.1\r\nContent-Type: application/json\r\n"
        let length = "Content-Length: \(body.count)\r\n"
        let valid = Data((head + length + "\r\n").utf8) + body
        #expect(NativeCompanionServer.parseRawHTTPRequest(valid)?.body == body)
        for headers in [
            "", length + "content-length: \(body.count)\r\n", "Content-Length: \(body.count + 1)\r\n",
            length + "Transfer-Encoding: chunked\r\n",
        ] {
            let invalid = Data((head + headers + "\r\n").utf8) + body
            #expect(NativeCompanionServer.parseRawHTTPRequest(invalid) == nil)
        }
    }

    private struct PairedTextFileCapabilities: Decodable {
        let nativeChatTextOnly: Bool?
        let supportsNativeTextFileSend: Bool?
    }

    private struct PairedTextFileReceipt: Decodable, Equatable {
        let threadId: String
        let messageId: String
        let textFileBytes: Int
    }

    private static let textFilePath = "/api/bots/bot-a/send-text-file"

    private static func makeTextFileDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private static func textFileNames(in directory: URL) throws -> [String] {
        let attachments = directory.appendingPathComponent("attachments", isDirectory: true)
        let manager = FileManager.default
        guard manager.fileExists(atPath: attachments.path) else { return [] }
        return try manager.contentsOfDirectory(atPath: attachments.path).sorted()
    }

    private static func pairTextFileDevice(
        _ server: NativeCompanionServer, name: String = PairingFixture.deviceName
    ) async throws -> (token: String, id: String, headers: [String: String]) {
        let harness = ClientHarness(server: server)
        defer { harness.close() }
        let paired = try await CompanionClient.pair(
            connection: harness.connection, credential: PairingFixture.code, deviceName: name, session: harness.session
        )
        return (paired.token, paired.device.id, ["Authorization": "Bearer \(paired.token)"])
    }

    private static func textFileBody(
        bytes: Data, text: String = "Review the attachment", threadID: String = "thread-a", requestID: String = "file-request"
    ) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "text": text, "threadId": threadID, "idempotencyKey": requestID, "textFileBase64": bytes.base64EncodedString()
        ])
    }

    private static func postTextFile(
        _ server: NativeCompanionServer, body: Data, headers: [String: String]
    ) async -> CompanionHTTPResponse {
        let requestHeaders = headers.merging(["Content-Type": "application/json"]) { original, _ in original }
        return await server.handleRequest(.init(method: "POST", path: textFilePath, headers: requestHeaders, body: body))
    }

    private actor PairedTextFileDriver {
        private enum Failure: Error { case rejectedAdmission }

        let database: DatabaseService
        private(set) var prompts: [String] = []
        private(set) var attempts = 0
        private var nextFails = false
        private var nextAdmissionGate: AsyncStream<Void>?
        private var nextSyncGate: AsyncStream<Void>?
        private(set) var staging = false
        private var continuation: AsyncStream<Frame>.Continuation?

        init(database: DatabaseService) { self.database = database }

        func makeBroker() -> NativeCompanionChat {
            NativeCompanionChat(database: database, stop: { _, _ in await self.finish() }, send: { bot, thread, text, id in
                try await self.start(bot: bot, thread: thread, text: text, id: id)
            })
        }

        func failNext() { nextFails = true }
        func pauseNextAdmission(until gate: AsyncStream<Void>) { nextAdmissionGate = gate }
        func pauseNextFileSync(until gate: AsyncStream<Void>) { nextSyncGate = gate }

        private func waitForFileSyncIfNeeded() async {
            guard let gate = nextSyncGate else { return }
            nextSyncGate = nil
            staging = true
            defer { staging = false }
            for await _ in gate { }
        }

        func start(bot: String, thread: String, text: String, id: String) async throws -> AsyncStream<Frame> {
            attempts += 1
            if nextFails {
                nextFails = false
                throw Failure.rejectedAdmission
            }
            if let gate = nextAdmissionGate {
                nextAdmissionGate = nil
                for await _ in gate { }
            }
            let claim = try await database.claimCompanionPrompt(
                .init(id: id, threadId: thread, role: "user", content: text), botId: bot, roomId: nil,
                beforePairedFileSync: { await self.waitForFileSyncIfNeeded() }
            )
            guard claim == .stored else { throw Failure.rejectedAdmission }
            let (stream, continuation) = AsyncStream<Frame>.makeStream()
            self.continuation = continuation
            prompts.append(text)
            return stream
        }

        func finish() {
            continuation?.finish()
            continuation = nil
        }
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
