import CryptoKit
import Foundation
import Testing
@testable import CompanionCore

struct NativePairedApprovalRouteTests {
    private static let botID = "approval-fixture-bot"
    private static let threadID = "approval-fixture-main"
    private static let otherThreadID = "approval-fixture-other"
    private static let code = "634198"
    private static let questionChoice = "Keep Draft"

    enum Answer: String, CaseIterable, Sendable {
        case allow, deny, answer

        var outcome: String {
            switch self {
            case .allow: "allowed-once"
            case .deny: "rejected"
            case .answer: "answered"
            }
        }

        fileprivate var message: String? {
            self == .answer ? NativePairedApprovalRouteTests.questionChoice : nil
        }

        fileprivate var providerValue: String { message ?? rawValue }
    }

    @Test(arguments: Answer.allCases)
    func confirmsTheExactDecisionOnlyAfterProviderDelivery(_ answer: Answer) async throws {
        try await Self.withFixture(answer: answer) { fixture in
            let row = try await fixture.openPendingCard()
            let card = try #require(row.card)
            let requestID = try #require(card.requestId)
            #expect(row.kind == .options)
            #expect(card.isPermission == (answer != .answer))
            #expect(card.options == (answer == .answer ? [Self.questionChoice, "Discard"] : ["Allow Once", "Deny"]))

            if answer == .answer {
                #expect(try await fixture.respond(id: requestID, answer: .allow).status == 409)
                #expect(try await fixture.respond(id: requestID, answer: .answer, message: "keep draft").status == 409)
            } else {
                #expect(try await fixture.respond(id: requestID, answer: .answer).status == 409)
            }

            let submission = Task {
                let response = try await fixture.respond(id: requestID, answer: answer)
                await fixture.provider.markHTTPFinished()
                return response
            }
            defer { submission.cancel() }

            let selected = try await Self.waitForValue { await fixture.provider.selected }
            #expect(selected == answer.providerValue)
            let duplicate = try await fixture.respond(id: requestID, answer: answer)
            #expect(duplicate.status == 409)
            #expect(await !fixture.provider.httpFinished)

            await fixture.provider.releaseDelivery(true)
            let response = try await submission.value
            #expect(response.status == 200)
            let receipt = try JSONDecoder().decode(Receipt.self, from: response.body)
            #expect(receipt.ok)
            #expect(receipt.outcome == answer.outcome)
            #expect(try await fixture.respond(id: requestID, answer: answer).status == 409)
            try await fixture.waitUntilClosed(requestID)
        }
    }

    @Test
    func rejectsInvalidWrongThreadRevokedAndStoppedRequests() async throws {
        try await Self.withFixture(answer: .allow) { fixture in
            let row = try await fixture.openPendingCard()
            let requestID = try #require(row.card?.requestId)

            let malformed = [
                "{",
                #"{"requestId":1,"behavior":"allow"}"#,
                #"{"requestId":"\#(requestID)"}"#,
                #"{"requestId":"","behavior":"allow"}"#,
                #"{"requestId":"\#(requestID)","behavior":"always-allow"}"#,
                #"{"requestId":"\#(requestID)","behavior":"answer"}"#,
                #"{"requestId":"\#(requestID)","behavior":"answer","message":""}"#,
                #"{"requestId":"\#(requestID)","behavior":"allow","message":"Allow Once"}"#,
                #"{"requestId":"\#(requestID)","behavior":"allow","scope":"permanent"}"#
            ]
            for payload in malformed {
                let response = try await fixture.post(body: Data(payload.utf8), token: fixture.pairing.token)
                #expect(response.status == 400, "Invalid body accepted: \(payload)")
            }
            #expect(try await fixture.respond(id: requestID, answer: .allow, threadID: Self.otherThreadID).status == 409)

            let second = try await fixture.pairAnotherPhone()
            #expect(await fixture.server.revokeDevice(id: second.device.id))
            let authorizationBody = try JSONEncoder().encode(ResponseBody(requestId: requestID, behavior: "allow"))
            #expect(try await fixture.post(body: authorizationBody, token: second.token).status == 401)
            #expect(try await fixture.post(body: authorizationBody, token: nil).status == 401)
            #expect(await fixture.provider.selected == nil)
            #expect(try await fixture.pendingCard()?.id == row.id)

            try await fixture.client.interrupt(botId: Self.botID, threadId: Self.threadID)
            #expect(try await fixture.respond(id: requestID, answer: .allow).status == 409)
            try await fixture.waitUntilClosed(requestID)
            #expect(await fixture.provider.selected == nil)
        }
    }

    @Test
    func closedRequestAfterProviderWriteFailureReturnsNoSuccessReceipt() async throws {
        try await Self.withFixture(answer: .allow) { fixture in
            let row = try await fixture.openPendingCard()
            let requestID = try #require(row.card?.requestId)
            let submission = Task { try await fixture.respond(id: requestID, answer: .allow) }
            defer { submission.cancel() }

            let selected = try await Self.waitForValue { await fixture.provider.selected }
            #expect(selected == "allow")
            await fixture.provider.releaseDelivery(false)
            let response = try await submission.value
            #expect(response.status == 409)
            #expect((try? JSONDecoder().decode(Receipt.self, from: response.body).ok) != true)
            #expect(try await fixture.respond(id: requestID, answer: .allow).status == 409)
            try await fixture.waitUntilClosed(requestID)
        }
    }

    @Test
    func startsLiveActivityOncePerOfflineRecipientAndFallsBackToAnAlert() async throws {
        let transport = APNsCapture()
        try await Self.withFixture(answer: .allow, pushCapture: transport) { fixture in
            let liveOnlyToken = String(repeating: "11", count: 32)
            let bothLiveToken = String(repeating: "22", count: 32)
            let bothAlertToken = String(repeating: "33", count: 32)
            let alertOnlyToken = String(repeating: "44", count: 32)
            try await fixture.client.registerLiveActivityToken(liveOnlyToken, kind: .pushToStart)

            // None of these phones opens an event stream.
            let both = try await fixture.pairAnotherPhone(named: "Dual Token Fixture Phone")
            let bothClient = CompanionClient(connection: fixture.connection, token: both.token, session: fixture.session)
            try await bothClient.registerLiveActivityToken(bothLiveToken, kind: .pushToStart)
            try await bothClient.registerPushToken(bothAlertToken)

            let alertOnly = try await fixture.pairAnotherPhone(named: "Alert Only Fixture Phone")
            let alertClient = CompanionClient(
                connection: fixture.connection, token: alertOnly.token, session: fixture.session
            )
            try await alertClient.registerPushToken(alertOnlyToken)

            let row = try await fixture.openPendingCard()
            let requestID = try #require(row.card?.requestId)
            let pushes = try await Self.waitForValue {
                let sent = await transport.sent
                return sent.count >= 3 ? sent : nil
            }
            #expect(pushes.count == 3)
            #expect(pushes.compactMap(\.token).sorted() == [liveOnlyToken, bothLiveToken, alertOnlyToken])
            #expect(pushes.allSatisfy { $0.host == "api.sandbox.push.apple.com" })

            for (token, deviceID) in [(liveOnlyToken, fixture.pairing.device.id), (bothLiveToken, both.device.id)] {
                let push = try #require(pushes.first { $0.token == token })
                #expect(push.pushType == "liveactivity")
                #expect(push.topic == "app.botfleet.ios.push-type.liveactivity")
                #expect(push.priority == "10")
                let payload = try #require(try JSONSerialization.jsonObject(with: push.body) as? [String: Any])
                let aps = try #require(payload["aps"] as? [String: Any])
                #expect(aps["event"] as? String == "start")
                #expect(aps["attributes-type"] as? String == "BotActivityAttributes")
                let attributes = try #require(aps["attributes"] as? [String: Any])
                #expect(attributes["approvalPairingId"] as? String == deviceID)
                #expect(attributes["botId"] as? String == Self.botID)
                #expect(attributes["threadId"] as? String == Self.threadID)
                let state = try #require(aps["content-state"] as? [String: Any])
                #expect(state["requestId"] as? String == requestID)
                #expect(state["messageId"] as? String == row.id)
                #expect(state["options"] as? [String] == row.card?.options)
            }

            let fallback = try #require(pushes.first { $0.token == alertOnlyToken })
            #expect(fallback.topic == "app.botfleet.ios")
            #expect(fallback.pushType == "alert")
            let fallbackPayload = try #require(try JSONSerialization.jsonObject(with: fallback.body) as? [String: Any])
            #expect(fallbackPayload["requestId"] as? String == requestID)
            #expect(fallbackPayload["approvalPairingId"] as? String == alertOnly.device.id)

            try await fixture.client.interrupt(botId: Self.botID, threadId: Self.threadID)
            try await fixture.waitUntilClosed(requestID)
            #expect(await transport.sent.count == 3)
        }
    }

    @Test(arguments: [Answer.allow, .answer])
    func linkedMacDeliversTheExactPendingCardWithoutALocalSigner(_ answer: Answer) async throws {
        let relay = try await ApprovalGateFixture.make()
        defer { relay.cleanUp() }
        try await Self.withFixture(answer: answer, relay: relay.relay) { fixture in
            let token = String(repeating: "a7", count: 32)
            try await fixture.client.registerLiveActivityToken(token, kind: .pushToStart)
            _ = try await fixture.client.macApprovalLink(.enableMac(
                bridgeOrigin: ApprovalGateFixture.bridge, tokenKind: .pushToStart
            ))
            let row = try await fixture.openPendingCard()
            let wire = try await Self.waitForValue { await relay.capture.events.first }
            let body = try #require(try JSONSerialization.jsonObject(with: wire) as? [String: Any])
            #expect(Set(body.keys) == Set([
                "macDeviceId", "grant", "issuedAtMs", "botId", "threadId", "requestId", "messageId",
                "name", "color", "line", "options", "isPermission"
            ]))
            #expect(body["macDeviceId"] as? String == fixture.pairing.device.id)
            #expect(body["botId"] as? String == Self.botID)
            #expect(body["threadId"] as? String == Self.threadID)
            #expect(body["messageId"] as? String == row.id)
            #expect(body["requestId"] as? String == row.card?.requestId)
            #expect(body["options"] as? [String] == row.card?.options)
            #expect(body["isPermission"] as? Bool == (answer != .answer))
            #expect(!String(decoding: wire, as: UTF8.self).contains(token))
            #expect(!String(decoding: wire, as: UTF8.self).contains(fixture.pairing.token))
            let grant = try #require(body["grant"] as? String)
            let status = await fixture.server.handleRequest(CompanionHTTPRequest(
                method: "GET", path: "/api/companion/mac-approval-link",
                headers: ["Authorization": "Bearer \(fixture.pairing.token)"]
            ))
            #expect(status.bodyString.contains(CompanionDeviceRegistry.tokenHash(for: grant)))
            #expect(!status.bodyString.contains(grant))
            #expect(!status.bodyString.contains("deviceProof"))
            let requestID = try #require(row.card?.requestId)
            try await fixture.client.interrupt(botId: Self.botID, threadId: Self.threadID)
            try await fixture.waitUntilClosed(requestID)
            #expect(await relay.capture.events.count == 1)
        }
    }

    enum WindowLinkChange: CaseIterable, Sendable {
        case disable, removeBridge, repairBridge
    }

    @Test(.timeLimit(.minutes(1)), arguments: WindowLinkChange.allCases)
    func queuedWindowFramesLoseTheirAudienceWhenTheLinkEnds(_ change: WindowLinkChange) async throws {
        let relay = try await ApprovalGateFixture.make()
        defer { relay.cleanUp() }
        try await Self.withFixture(answer: .allow, relay: relay.relay) { fixture in
            try await fixture.client.registerLiveActivityToken(String(repeating: "a7", count: 32), kind: .pushToStart)
            _ = try await fixture.client.macApprovalLink(.enableMac(
                bridgeOrigin: ApprovalGateFixture.bridge, tokenKind: .pushToStart
            ))
            let deviceID = fixture.pairing.device.id
            let otherPhone = try await fixture.pairAnotherPhone()
            let auth = ["Authorization": "Bearer \(fixture.pairing.token)"]
            let live = await fixture.server.subscribeSSEFrames(deviceId: deviceID)
            var liveReader = live.stream.makeAsyncIterator()
            let hello = try #require(await liveReader.next())
            let helloLine = Self.render(hello, deviceID: deviceID).dropFirst("data: ".count)
            let cursor = try #require(
                (try JSONSerialization.jsonObject(with: Data(helloLine.utf8)) as? [String: Any])?["cursor"] as? String
            )

            let window = try await fixture.openWindowApproval()
            defer { window.result.cancel() }
            let row = try await Self.waitForValue { try await fixture.pendingCard() }
            let requestID = try #require(row.card?.requestId)
            let id = try #require(UUID(uuidString: requestID))
            let page = CompanionHTTPRequest(method: "GET", path: "/api/events",
                                           headers: auth.merging(["Last-Event-ID": cursor]) { _, value in value })
            let eventID = try await Self.waitForValue {
                let replay = await fixture.server.handleRequest(page)
                return replay.bodyString.components(separatedBy: "\n\n")
                    .first(where: { $0.contains(row.id) })?.split(separator: "\n").first.map(String.init)
            }
            #expect(eventID.hasPrefix("id: "))
            let eventSeq = try #require(eventID.split(separator: ":").last.flatMap { Int($0) })
            // Both the live stream and this replay are buffered before the authorization change.
            let replay = await fixture.server.subscribeSSEFrames(deviceId: deviceID, sinceSeq: hello.seq)
            // The iPhone asks for a page. An unqueried GET selects the
            // legacy persisted-only DTO with no transient approval cards.
            let thread = CompanionHTTPRequest(
                method: "GET", path: "/api/threads/\(Self.threadID)/messages", queryItems: ["limit": "50"], headers: auth
            )
            let fleet = CompanionHTTPRequest(method: "GET", path: "/api/bots?messages=10", headers: auth)
            let focused = CompanionHTTPRequest(
                method: "GET", path: thread.path, queryItems: ["around": row.id], headers: auth
            )
            let snapshots = [
                await fixture.server.handleRequest(thread),
                await fixture.server.handleRequest(fleet),
                await fixture.server.handleRequest(focused),
            ]
            for snapshot in snapshots {
                #expect(snapshot.statusCode == 200)
                #expect(Self.httpWire(snapshot).contains(row.id))
            }
            let ordinarySnapshot = await fixture.server.handleRequest(CompanionHTTPRequest(
                method: "GET", path: thread.path, queryItems: thread.queryItems,
                headers: ["Authorization": "Bearer \(otherPhone.token)"]
            ))
            #expect(ordinarySnapshot.statusCode == 200)
            #expect(!Self.httpWire(ordinarySnapshot).contains(row.id))

            switch change {
            case .disable:
                _ = try await fixture.client.macApprovalLink(.disable)
            case .removeBridge:
                try await relay.store.remove(id: relay.host.id, controllerID: nil, leasedHostIDs: [])
            case .repairBridge:
                var replacement = relay.host
                replacement.origin = try HostOrigin("https://replacement.example.com")
                replacement.credentialID = UUID().uuidString
                try await relay.store.replaceRemoteOrigin(of: relay.host, with: replacement, placement: PlacementSettings())
            }

            for snapshot in snapshots {
                let wire = Self.httpWire(snapshot)
                #expect(wire.hasPrefix("HTTP/1.1 409 "))
                #expect(!wire.contains(row.id))
            }
            #expect(Self.httpWire(ordinarySnapshot).hasPrefix("HTTP/1.1 200 "))

            let expected = "\(eventID)\ndata: {\"kind\":\"noop\",\"seq\":\(eventSeq)}\n\n"
            var replayReader = replay.stream.makeAsyncIterator()
            // The handshake reports the high-water mark, before replaying
            // any buffered frames with that sequence number or earlier.
            let replayHello = try #require(await replayReader.next())
            #expect(Self.render(replayHello, deviceID: deviceID).contains("\"resumed\":true"))
            let liveFrame = try #require(await Self.frame(sequence: eventSeq, from: &liveReader))
            let replayFrame = try #require(await Self.frame(sequence: eventSeq, from: &replayReader))
            for frame in [liveFrame, replayFrame] {
                #expect(Self.render(frame, deviceID: deviceID) == expected)
                #expect(Self.render(frame, deviceID: otherPhone.device.id) == expected)
            }
            let state = await fixture.server.handleRequest(CompanionHTTPRequest(
                method: "GET", path: "/api/companion/mac-approval-link", headers: auth
            ))
            #expect(state.statusCode == (change == .disable ? 200 : 409))
            #expect(try await fixture.pendingCard() == nil)
            #expect(try await fixture.respond(id: requestID, answer: .allow).status == 409)

            #expect(await window.questions.answer(questionID: id, choice: "Allow Once"))
            #expect(await window.result.value)
        }
    }

    private static func render(_ frame: NativeCompanionServer.SSEFrame, deviceID: String) -> String {
        var result = ""
        frame.deliver(to: deviceID) { result = $0 }
        return result
    }

    private static func httpWire(_ response: CompanionHTTPResponse) -> String {
        var wire = ""
        NativeCompanionServer.deliverHTTPResponse(response) { wire = String(decoding: $0, as: UTF8.self) }
        return wire
    }

    private static func frame(
        sequence: Int, from frames: inout AsyncStream<NativeCompanionServer.SSEFrame>.Iterator
    ) async -> NativeCompanionServer.SSEFrame? {
        while let frame = await frames.next() {
            if frame.seq == sequence { return frame }
            if frame.seq > sequence { return nil }
        }
        return nil
    }

    private actor APNsCapture {
        struct Push: Sendable {
            let token: String?
            let host: String?
            let pushType: String?
            let topic: String?
            let priority: String?
            let body: Data
        }

        private(set) var sent: [Push] = []

        func record(_ request: URLRequest) -> (statusCode: Int, body: Data) {
            sent.append(Push(
                token: request.url?.lastPathComponent,
                host: request.url?.host,
                pushType: request.value(forHTTPHeaderField: "apns-push-type"),
                topic: request.value(forHTTPHeaderField: "apns-topic"),
                priority: request.value(forHTTPHeaderField: "apns-priority"),
                body: request.httpBody ?? Data()
            ))
            return (200, Data())
        }
    }

    private struct Receipt: Decodable {
        let ok: Bool
        let outcome: String
    }

    private struct ResponseBody: Encodable {
        let requestId: String
        let behavior: String
        var message: String? = nil
    }

    private struct HTTPReply: Sendable {
        let status: Int
        let body: Data
    }

    private struct Fixture: Sendable {
        let server: NativeCompanionServer
        let broker: NativeCompanionChat
        let foreground: NativeForegroundChatActivity
        let provider: Provider
        let session: URLSession
        let connection: Connection
        let pairing: PairResponse

        var client: CompanionClient {
            CompanionClient(connection: connection, token: pairing.token, session: session)
        }

        func pairAnotherPhone(named name: String = "Second Fixture Phone") async throws -> PairResponse {
            await server.openPairingWindow(code: NativePairedApprovalRouteTests.code)
            return try await CompanionClient.pair(
                connection: connection, credential: NativePairedApprovalRouteTests.code,
                deviceName: name, session: session
            )
        }

        func pendingCard() async throws -> Message? {
            let page = try await client.messages(threadId: NativePairedApprovalRouteTests.threadID)
            return page.messages.first { $0.kind == .options && $0.card?.isPending == true }
        }

        func openPendingCard() async throws -> Message {
            _ = try await client.send(
                text: "Review this fixture change", toBot: NativePairedApprovalRouteTests.botID,
                threadId: NativePairedApprovalRouteTests.threadID,
                idempotencyKey: "approval-fixture-request", retryOnTransportFailure: false
            )
            return try await NativePairedApprovalRouteTests.waitForValue { try await pendingCard() }
        }

        func openWindowApproval() async throws -> (questions: NativeMacPresetQuestions, result: Task<Bool, Never>) {
            let destination = NativeCompanionChat.Destination.bot(
                id: NativePairedApprovalRouteTests.botID, threadId: NativePairedApprovalRouteTests.threadID
            )
            let generation = UUID()
            foreground.begin(destination, generation: generation, stop: { true })
            let questions = NativeMacPresetQuestions()
            try #require(await questions.bind(generation: generation))
            let turn = try #require(await broker.openWindowInteraction(
                destination, generation: generation, authorization: questions.windowApprovalAuthorization, questions: questions
            ))
            let result = Task {
                await NativeWindowApprovalAttempt.$current.withValue(NativeWindowApprovalAttempt()) {
                    guard let response = await turn.requestForDelivery(
                        tool: "Window Fixture Tool", description: "Review a fixture update in the Mac window"
                    ) else { return false }
                    let delivered = response.canDeliver
                    response.recordDelivery(delivered)
                    return delivered && response.value == .allowOnce
                }
            }
            return (questions, result)
        }

        func waitUntilClosed(_ requestID: String) async throws {
            let _: Bool = try await NativePairedApprovalRouteTests.waitForValue {
                let page = try await client.messages(threadId: NativePairedApprovalRouteTests.threadID)
                return page.messages.contains { $0.card?.requestId == requestID && $0.card?.isPending == true }
                    ? nil : true
            }
        }

        func respond(
            id: String, answer: Answer, message: String? = nil, threadID: String = NativePairedApprovalRouteTests.threadID
        ) async throws -> HTTPReply {
            let body = try JSONEncoder().encode(ResponseBody(
                requestId: id, behavior: answer.rawValue, message: message ?? answer.message
            ))
            return try await post(body: body, token: pairing.token, threadID: threadID)
        }

        func post(
            body: Data, token: String?, threadID: String = NativePairedApprovalRouteTests.threadID
        ) async throws -> HTTPReply {
            let url = try #require(URL(string: "http://127.0.0.1:\(connection.port)/api/threads/\(threadID)/respond"))
            var request = URLRequest(url: url, timeoutInterval: 5)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            request.httpBody = body
            let (responseBody, response) = try await session.data(for: request)
            return HTTPReply(status: try #require((response as? HTTPURLResponse)?.statusCode), body: responseBody)
        }
    }

    private actor Provider {
        private let database: DatabaseService
        private let answer: Answer
        private let deliveries: AsyncStream<Bool>
        private let release: AsyncStream<Bool>.Continuation
        private var turnTask: Task<Void, Never>?
        private(set) var selected: String?
        private(set) var httpFinished = false

        init(database: DatabaseService, answer: Answer) {
            self.database = database
            self.answer = answer
            (deliveries, release) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        }

        func start(threadID: String, text: String, messageID: String) async throws -> AsyncStream<Frame> {
            try await database.insertMessage(MessageRecord(
                id: messageID, threadId: threadID, role: "user", content: text
            ))
            let turn = try #require(NativeInteractiveApprovalBroker.providerTurn)
            let (frames, continuation) = AsyncStream<Frame>.makeStream()
            let task = Task {
                defer { continuation.finish() }
                if answer == .answer {
                    let question = NativeInteractiveApprovalBroker.Question(
                        title: "Draft Handling", prompt: "What should happen to this draft?", choices: [
                            .init(label: NativePairedApprovalRouteTests.questionChoice, detail: "Leave the draft in place."),
                            .init(label: "Discard", detail: "Remove the draft.")
                        ]
                    )
                    guard let question, let response = await turn.askForDelivery(question) else { return }
                    let delivered = await waitForDelivery(choice: response.value)
                    response.recordDelivery(delivered && response.canDeliver)
                } else {
                    guard let response = await turn.requestForDelivery(
                        tool: "Fixture Tool", description: "Review a fixture update"
                    ) else { return }
                    let delivered = await waitForDelivery(choice: response.value == .allowOnce ? "allow" : "deny")
                    response.recordDelivery(delivered && response.canDeliver)
                }
            }
            turnTask = task
            continuation.onTermination = { _ in task.cancel() }
            return frames
        }

        private func waitForDelivery(choice: String) async -> Bool {
            selected = choice
            var iterator = deliveries.makeAsyncIterator()
            return await iterator.next() == true
        }

        func markHTTPFinished() { httpFinished = true }

        func releaseDelivery(_ delivered: Bool) { release.yield(delivered) }

        func stop() {
            turnTask?.cancel()
            release.finish()
        }
    }

    private static func withFixture(
        answer: Answer, pushCapture: APNsCapture? = nil, relay: NativeMacApprovalRelay? = nil,
        run: (Fixture) async throws -> Void
    ) async throws {
        let database = try DatabaseService(path: ":memory:")
        let rawBot = #"""
        {"id":"approval-fixture-bot","threadId":"approval-fixture-main","name":"Fixture Bot","title":"Assistant",
        "description":"","notifications":\#(pushCapture != nil || relay != nil),"color":"blue","unread":false,
        "modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1}
        """#
        try await database.upsertBot(StoredBotRecord(
            id: botID, name: "Fixture Bot", threadId: threadID, createdAt: 1, rawJSON: rawBot
        ))
        try await database.upsertThread(ThreadRecord(id: threadID, title: "Main", botId: botID))
        try await database.upsertThread(ThreadRecord(id: otherThreadID, title: "Other", botId: botID))

        let provider = Provider(database: database, answer: answer)
        let foreground = NativeForegroundChatActivity()
        let broker = NativeCompanionChat(database: database, foreground: foreground, stop: { _, _ in
            await provider.stop()
        }, send: { _, threadID, text, messageID in
            try await provider.start(threadID: threadID, text: text, messageID: messageID)
        })
        let server: NativeCompanionServer
        if let relay {
            server = NativeCompanionServer(database: database, pairingCode: code, approvalRelay: relay)
            try #require(await server.bindPairedChat(broker, for: database))
        } else if let pushCapture {
            let apns = NativeAPNsProvider(
                signingMaterial: P256.Signing.PrivateKey(),
                keyId: "FIXTUREKEY",
                teamId: "FIXTURETEAM",
                production: false
            )
            server = NativeCompanionServer(
                database: database,
                pairingCode: code,
                apnsProvider: apns,
                apnsTransport: { request in await pushCapture.record(request) }
            )
            try #require(await server.bindPairedChat(broker, for: database))
        } else {
            server = await NativeCompanionServer.withPairedChat(database: database, pairingCode: code, nativeChat: broker)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 8
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        do {
            let port = try #require(try await server.startListening(port: 0))
            let connection = Connection(name: "Approval Fixture", host: "127.0.0.1", port: Int(port))
            let pairing = try await CompanionClient.pair(
                connection: connection, credential: code, deviceName: "Fixture Phone", session: session
            )
            try await run(Fixture(
                server: server, broker: broker, foreground: foreground, provider: provider,
                session: session, connection: connection, pairing: pairing
            ))
        } catch {
            await provider.stop()
            await server.stopListening()
            throw error
        }
        await provider.stop()
        await server.stopListening()
    }

    private enum FixtureError: Error { case timedOut }

    private static func waitForValue<Value>(
        _ read: () async throws -> Value?
    ) async throws -> Value {
        let deadline = ContinuousClock.now + .seconds(4)
        repeat {
            if let value = try await read() { return value }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        throw FixtureError.timedOut
    }
}
