import Foundation
import XCTest
@testable import CompanionCore

private final class TaskSafetyRequestStub: URLProtocol {
    struct Capture {
        let method: String?
        let path: String
        let body: Data?
    }

    static let lock = NSLock()
    static var captures: [Capture] = []
    static var failFirstTransport = false
    static var statusCode = 200
    static var responseBody = Data(#"{"ok":true}"#.utf8)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        let body = Self.readBody(from: request)
        Self.captures.append(Capture(
            method: request.httpMethod,
            path: request.url?.path ?? "",
            body: body
        ))
        let attempt = Self.captures.count
        let shouldFail = Self.failFirstTransport && attempt == 1
        let statusCode = Self.statusCode
        let responseBody = Self.responseBody
        Self.lock.unlock()

        if shouldFail {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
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
        failFirstTransport: Bool = false,
        statusCode: Int = 200,
        responseBody: Data = Data(#"{"ok":true}"#.utf8)
    ) {
        lock.lock()
        captures = []
        self.failFirstTransport = failFirstTransport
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

final class TaskSafetyClientTests: XCTestCase {
    private var session: URLSession!
    private var client: CompanionClient!

    override func setUp() {
        super.setUp()
        TaskSafetyRequestStub.reset()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TaskSafetyRequestStub.self]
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

    func testBotSendBindsDisplayedTaskAndPendingIdempotencyKey() async throws {
        _ = try await client.send(
            text: "Review this",
            toBot: "bot-1",
            threadId: "task-visible",
            idempotencyKey: "pending-uuid"
        )

        let request = try XCTUnwrap(TaskSafetyRequestStub.captured().only)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/api/bots/bot-1/messages")
        XCTAssertEqual(try json(request.body), [
            "idempotencyKey": "pending-uuid",
            "text": "Review this",
            "threadId": "task-visible",
        ])
    }

    func testASendIntoAnotherConversationTakesThePerContextRouteAndReadsTheQueueAnswer() async throws {
        TaskSafetyRequestStub.reset(
            statusCode: 202,
            responseBody: Data(#"{"ok":true,"queued":true,"queueId":"q-viewed","threadId":"task-b"}"#.utf8)
        )

        let result = try await client.send(
            text: "When you can",
            toBot: "bot-1",
            otherThread: "task-b",
            idempotencyKey: "viewed-uuid"
        )

        let request = try XCTUnwrap(TaskSafetyRequestStub.captured().only)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/api/bots/bot-1/threads/task-b/messages")
        XCTAssertEqual(try json(request.body), ["idempotencyKey": "viewed-uuid", "text": "When you can"])
        XCTAssertEqual(result.queued, true)
        XCTAssertEqual(result.queueId, "q-viewed")
        XCTAssertEqual(result.threadId, "task-b")
    }

    func testRoomSendBindsDisplayedTaskAndPendingIdempotencyKey() async throws {
        try await client.send(
            text: "Compare options",
            toRoom: "room-1",
            threadId: "room-task-visible",
            idempotencyKey: "pending-room-uuid"
        )

        let request = try XCTUnwrap(TaskSafetyRequestStub.captured().only)
        XCTAssertEqual(request.path, "/api/groups/room-1/messages")
        XCTAssertEqual(try json(request.body), [
            "idempotencyKey": "pending-room-uuid",
            "text": "Compare options",
            "threadId": "room-task-visible",
        ])
    }

    func testRoomMessagePinSendsExplicitNullsAndTheDisplayedThread() async throws {
        try await client.setRoomMessagePin(id: "room-1", threadId: "task-1",
                                           pinnedMessageId: "message-1", expectedPinnedMessageId: nil)
        try await client.setRoomMessagePin(id: "room-1", threadId: "task-1",
                                           pinnedMessageId: nil, expectedPinnedMessageId: "message-1")

        let requests = TaskSafetyRequestStub.captured()
        XCTAssertEqual(requests.map(\.method), ["PATCH", "PATCH"])
        XCTAssertEqual(requests.map(\.path), Array(repeating: "/api/groups/room-1/message-pin", count: 2))
        let pinRaw = try XCTUnwrap(requests.first?.body)
        let pin = try XCTUnwrap(JSONSerialization.jsonObject(with: pinRaw) as? [String: Any])
        XCTAssertEqual(pin["threadId"] as? String, "task-1")
        XCTAssertEqual(pin["pinnedMessageId"] as? String, "message-1")
        XCTAssertTrue(pin["expectedPinnedMessageId"] is NSNull)
        let clearRaw = try XCTUnwrap(requests.last?.body)
        let clear = try XCTUnwrap(JSONSerialization.jsonObject(with: clearRaw) as? [String: Any])
        XCTAssertEqual(clear["threadId"] as? String, "task-1")
        XCTAssertTrue(clear["pinnedMessageId"] is NSNull)
        XCTAssertEqual(clear["expectedPinnedMessageId"] as? String, "message-1")
    }

    func testRoomUnpinDoesNotRetryWithoutItsExpectedPinOnAnOlderHost() async throws {
        TaskSafetyRequestStub.reset(statusCode: 404, responseBody: Data(#"{"error":"no route"}"#.utf8))
        do {
            try await client.setRoomMessagePin(id: "room-1", threadId: "task-1",
                                               pinnedMessageId: nil, expectedPinnedMessageId: "message-1")
            XCTFail("An older host did not change the pin")
        } catch APIError.status(code: 404, message: _) {
            XCTAssertEqual(TaskSafetyRequestStub.captured().map(\.path), ["/api/groups/room-1/message-pin"])
        }
    }

    func testHostedRoomRenameSendsTheDisplayedIdentityAndExpectedName() async throws {
        let room = hostedRoomFixture()
        var renamed = room
        renamed.name = "Planning"
        try stubHostedRoomReply(renamed)

        let reply = try await client.editHostedRoom(room, change: .rename("Planning"))

        try assertHostedRoomEdit([
            "threadId": "room-thread",
            "createdAt": 1_000,
            "expectedName": "Room",
            "name": "Planning",
        ])
        XCTAssertEqual(reply, renamed)
    }

    func testHostedRoomResponderSendsTheDisplayedRosterAndExpectedResponder() async throws {
        let room = hostedRoomFixture()
        let lead = GroupResponder(kind: "member", botId: "bot-b")
        var updated = room
        updated.defaultResponder = lead
        try stubHostedRoomReply(updated)

        let reply = try await client.editHostedRoom(room, change: .responder(lead), bots: [hostedRoomBotFixture()])

        try assertHostedRoomEdit([
            "threadId": "room-thread",
            "createdAt": 1_000,
            "expectedMemberIds": ["bot-b", "bot-a"],
            "expectedDefaultResponder": ["kind": "mentions"],
            "defaultResponder": ["kind": "member", "botId": "bot-b"],
        ])
        XCTAssertEqual(reply, updated)
    }

    func testHostedRoomResponderRejectsUnavailableMembersBeforeSending() async throws {
        let room = hostedRoomFixture()
        let active = try hostedRoomBotFixture()
        let change = HostedRoomChange.responder(.init(kind: "member", botId: active.id))
        var hidden = active
        hidden.hidden = true
        var off = active
        off.off = true
        var outsider = active
        outsider.id = "bot-outside"
        let outside = HostedRoomChange.responder(.init(kind: "member", botId: outsider.id))

        let cases: [(HostedRoomChange, [Bot])] = [
            (change, []), (change, [hidden]), (change, [off]),
            (change, [hidden, active]), (change, [active, hidden]),
            (change, [active, off]), (change, [active, active]),
            (outside, [outsider]),
        ]
        for (requested, bots) in cases {
            do {
                _ = try await client.editHostedRoom(room, change: requested, bots: bots)
                XCTFail("An unavailable member cannot be selected as the responder")
            } catch is APIError {
                XCTAssertTrue(TaskSafetyRequestStub.captured().isEmpty)
            }
        }
    }

    func testHostedRoomAcknowledgementKeepsNewerStateAndRejectsChangedMembers() {
        let room = hostedRoomFixture()
        var state = CompanionState()
        state.rooms = [room]
        state.rooms[0].unread = true
        state.rooms[0].pinnedMessageId = "new-pin"
        state.rooms[0].working = true
        let token = state.hydrationToken
        let change = HostedRoomChange.responder(.init(kind: "member", botId: "bot-b"))
        XCTAssertTrue(state.confirmRoomEdit(change, original: room, ifUnchangedSince: token))
        XCTAssertTrue(state.confirmRoomEdit(change, original: room, ifUnchangedSince: token))
        XCTAssertEqual(state.rooms[0].pinnedMessageId, "new-pin")
        XCTAssertTrue(state.rooms[0].unread && state.rooms[0].isWorking)
        state.rooms[0].defaultResponder = .init(kind: "everyone")
        XCTAssertFalse(state.confirmRoomEdit(change, original: room, ifUnchangedSince: token))
        XCTAssertEqual(state.rooms[0].defaultResponder.kind, "everyone")
        state.rooms[0].defaultResponder = room.defaultResponder
        state.rooms[0].memberIds.reverse()
        XCTAssertFalse(state.confirmRoomEdit(change, original: room, ifUnchangedSince: token))
        XCTAssertEqual(state.rooms[0].defaultResponder, room.defaultResponder)
        state.rooms[0].name = "Later"
        XCTAssertFalse(state.confirmRoomEdit(.rename("Earlier"), original: room, ifUnchangedSince: token))
        XCTAssertEqual(state.rooms[0].name, "Later")
    }

    func testRoomAcknowledgementSurvivesUnrelatedMessagesAndPinEvents() {
        let room = hostedRoomFixture()
        var state = CompanionState()
        state.rooms = [room]
        let token = state.hydrationToken
        let message = Message(id: "elsewhere", role: .user, kind: .text, at: 2_000)
        state.apply(.message(threadId: "another-thread", message: message))
        var pinned = room
        pinned.pinnedMessageId = "new-pin"
        state.apply(.room(pinned))
        XCTAssertNotEqual(state.hydrationToken, token)
        XCTAssertTrue(state.confirmRoomEdit(.rename("Planning"), original: room, ifUnchangedSince: token))
        XCTAssertEqual(state.rooms[0].name, "Planning")
        XCTAssertEqual(state.rooms[0].pinnedMessageId, "new-pin")
        XCTAssertEqual(state.transcript(forThread: "another-thread").last?.id, "elsewhere")
    }

    func testDelayedRoomAcknowledgementDoesNotApplyToRecreatedRoom() {
        let room = hostedRoomFixture()
        var state = CompanionState()
        state.rooms = [room]
        let token = state.hydrationToken
        state.apply(.roomDeleted(groupId: room.id))
        state.apply(.room(room))
        XCTAssertFalse(state.confirmRoomEdit(.rename("Planning"), original: room, ifUnchangedSince: token))
        XCTAssertEqual(state.rooms[0].name, room.name)
    }

    func testDelayedRoomAcknowledgementDoesNotUndoASecondEditorsReversal() {
        let room = hostedRoomFixture()
        var state = CompanionState()
        state.rooms = [room]
        let token = state.hydrationToken
        var changed = room
        changed.defaultResponder = .init(kind: "everyone")
        state.apply(.room(changed))
        state.apply(.room(room))
        let edit = HostedRoomChange.responder(changed.defaultResponder)
        XCTAssertFalse(state.confirmRoomEdit(edit, original: room, ifUnchangedSince: token))
        XCTAssertEqual(state.rooms[0].defaultResponder, room.defaultResponder)
    }

    func testDelayedRoomAcknowledgementSucceedsWhenTheStreamAlreadyConfirmedTheChange() {
        let room = hostedRoomFixture()
        var state = CompanionState()
        state.rooms = [room]
        let token = state.hydrationToken
        var updated = room
        updated.name = "Planning"
        updated.pinnedMessageId = "new-pin"
        state.apply(.room(updated))
        let updatedToken = state.hydrationToken
        XCTAssertNotEqual(updatedToken, token)

        XCTAssertTrue(state.confirmRoomEdit(.rename("Planning"), original: room, ifUnchangedSince: token))
        XCTAssertEqual(state.hydrationToken, updatedToken)
        XCTAssertEqual(state.rooms[0].pinnedMessageId, "new-pin")

        var replacement = CompanionState()
        replacement.rooms = [updated]
        XCTAssertFalse(replacement.confirmRoomEdit(.rename("Planning"), original: room, ifUnchangedSince: token))
    }

    func testHostedRoomNameUsesTheSameBoundaryAsTheServer() throws {
        let room = hostedRoomFixture()
        XCTAssertEqual(HostedRoomChange.trimmedName(" \u{FEFF}Planning\u{2009}\u{FEFF}"), "Planning")
        XCTAssertEqual(HostedRoomChange.trimmedName("\u{0085}Planning"), "\u{0085}Planning")
        XCTAssertEqual(HostedRoomChange.trimmedName("In\u{FEFF}side"), "In\u{FEFF}side")
        for raw in ["\u{FEFF}Planning", "Planning\u{FEFF}", "\u{FEFF}"] {
            XCTAssertThrowsError(try HostedRoomChange.rename(raw).payload(for: room))
        }
        XCTAssertNoThrow(try HostedRoomChange.rename("In\u{FEFF}side").payload(for: room))
    }

    func testHostedRoomRenameChecksTheLegacyNameAsUTF16() throws {
        let change = HostedRoomChange.rename("Planning")
        var room = hostedRoomFixture()
        room.name = String(repeating: "😀", count: 8_192)
        XCTAssertEqual(try change.payload(for: room).expectedName, room.name)
        room.name += "x"
        XCTAssertThrowsError(try change.payload(for: room))
        room.name = "legacy\0name"
        XCTAssertThrowsError(try change.payload(for: room))
    }

    func testHostedRoomEditRefusesAnOlderHostOrInvalidIDBeforeSending() async throws {
        let room = hostedRoomFixture()
        var missingCapability = room
        missingCapability.supportsScopedRoomEdits = nil
        var disabledCapability = room
        disabledCapability.supportsScopedRoomEdits = false
        var invalidID = room
        invalidID.id = "invalid room"

        var directMessage = room
        directMessage.dm = true
        var working = room
        working.working = true
        var waiting = room
        waiting.roomEditsBlocked = true
        var tooLong = room
        tooLong.threadId = String(repeating: "t", count: 129)
        for unavailableRoom in [missingCapability, disabledCapability, invalidID, directMessage, working, waiting, tooLong] {
            do {
                _ = try await client.editHostedRoom(unavailableRoom, change: .rename("Planning"))
                XCTFail("Expected the room edit to be refused before sending")
            } catch is APIError {
                XCTAssertTrue(TaskSafetyRequestStub.captured().isEmpty)
            }
        }
    }

    func testHostedRoomEditReturnsAConflictWithoutTryingAnUnguardedWrite() async throws {
        TaskSafetyRequestStub.reset(statusCode: 409, responseBody: Data(#"{"error":"room changed"}"#.utf8))

        do {
            _ = try await client.editHostedRoom(hostedRoomFixture(), change: .rename("Planning"))
            XCTFail("Expected the room edit to return the host's conflict")
        } catch APIError.status(code: 409, message: let message) {
            XCTAssertEqual(message, "room changed")
        }
        try assertHostedRoomEdit([
            "threadId": "room-thread",
            "createdAt": 1_000,
            "expectedName": "Room",
            "name": "Planning",
        ])
    }

    func testHostedRoomEditRefusesAReplyForDifferentRoomIdentity() async throws {
        let room = hostedRoomFixture()
        var wrongID = room
        wrongID.id = "room-2"
        var wrongThread = room
        wrongThread.threadId = "other-thread"
        var wrongCreation = room
        wrongCreation.createdAt += 1

        for var changedRoom in [wrongID, wrongThread, wrongCreation] {
            changedRoom.name = "Planning"
            try stubHostedRoomReply(changedRoom)
            do {
                _ = try await client.editHostedRoom(room, change: .rename("Planning"))
                XCTFail("Expected the room edit to reject a different room")
            } catch is APIError {
                XCTAssertEqual(TaskSafetyRequestStub.captured().count, 1)
            }
        }
    }

    func testHostedRoomEditRefusesAReplyWithoutTheRequestedChange() async throws {
        let room = hostedRoomFixture()
        let changes: [HostedRoomChange] = [.rename("Planning"), .responder(.init(kind: "everyone"))]

        for change in changes {
            try stubHostedRoomReply(room)
            do {
                _ = try await client.editHostedRoom(room, change: change)
                XCTFail("Expected the room edit to require the requested field in the reply")
            } catch is APIError {
                XCTAssertEqual(TaskSafetyRequestStub.captured().count, 1)
            }
        }
    }

    func testNativeBotMessagePinWritesUseTheScopedRouteAndCompareThePreviousPin() async throws {
        try await client.setBotMessagePin(id: "bot-1", threadId: "main-1",
                                          pinnedMessageId: "message-1", expectedPinnedMessageId: nil)
        try await client.setBotMessagePin(id: "bot-1", threadId: "main-1",
                                          pinnedMessageId: "message-2", expectedPinnedMessageId: "message-1")
        try await client.setBotMessagePin(id: "bot-1", threadId: "main-1",
                                          pinnedMessageId: nil, expectedPinnedMessageId: "message-2")

        let requests = TaskSafetyRequestStub.captured()
        XCTAssertEqual(requests.map(\.method), ["PATCH", "PATCH", "PATCH"])
        XCTAssertEqual(requests.map(\.path), Array(repeating: "/api/bots/bot-1/message-pin", count: 3))
        let bodies = try requests.map { request in
            let raw = try XCTUnwrap(request.body)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        }
        XCTAssertEqual(bodies.compactMap { $0["threadId"] as? String }, ["main-1", "main-1", "main-1"])
        XCTAssertEqual(bodies[0]["pinnedMessageId"] as? String, "message-1")
        XCTAssertTrue(bodies[0]["expectedPinnedMessageId"] is NSNull)
        XCTAssertEqual(bodies[1]["pinnedMessageId"] as? String, "message-2")
        XCTAssertEqual(bodies[1]["expectedPinnedMessageId"] as? String, "message-1")
        XCTAssertTrue(bodies[2]["pinnedMessageId"] is NSNull)
        XCTAssertEqual(bodies[2]["expectedPinnedMessageId"] as? String, "message-2")
    }

    func testNativeBotUnpinDoesNotRetryAnUnavailableRouteOrAStalePreviousPin() async throws {
        for status in [404, 409] {
            TaskSafetyRequestStub.reset(statusCode: status, responseBody: Data(#"{"error":"pin refused"}"#.utf8))
            do {
                try await client.setBotMessagePin(id: "bot-1", threadId: "main-1",
                                                  pinnedMessageId: nil, expectedPinnedMessageId: "message-1")
                XCTFail("The host refused the pin change")
            } catch APIError.status(code: let receivedStatus, message: _) {
                XCTAssertEqual(receivedStatus, status)
                XCTAssertEqual(TaskSafetyRequestStub.captured().map(\.path), ["/api/bots/bot-1/message-pin"])
            }
        }
    }

    func testRecordedSendLinksWAVAndOriginalTranscriptToTheTask() async throws {
        let recording = IncomingRecording(path: "/api/attachments/one.wav", transcript: "original")
        _ = try await client.send(
            text: "original", toBot: "bot-1", threadId: "task-visible",
            idempotencyKey: "pending-recorded", recording: recording
        )
        let request = try XCTUnwrap(TaskSafetyRequestStub.captured().only)
        XCTAssertEqual(request.path, "/api/bots/bot-1/messages")
        let raw = try XCTUnwrap(request.body)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertEqual(body["text"] as? String, "original")
        XCTAssertEqual(body["threadId"] as? String, "task-visible")
        let linked = try XCTUnwrap(body["recording"] as? [String: String])
        XCTAssertEqual(linked["path"], "/api/attachments/one.wav")
        XCTAssertEqual(linked["transcript"], "original")
        XCTAssertEqual(linked["engine"], "apple-on-device")
    }

    func testScopedRecordingReviewBindsSavedRecordingAndExactPreviousReview() async throws {
        let host = MacComposerHost.thisMac(origin: try HostOrigin("http://127.0.0.1:8810").url)
        let target = MacComposerTarget(generation: UUID(), address: .init(
            host: host, destination: .bot("bot"), threadId: "task-visible"
        ))
        var saved = Message(id: "recorded", role: .user, kind: .text, at: 1)
        saved.recording = .init(path: "/api/attachments/one.wav", transcript: "Original")
        for expected in [nil, RecordingReview(correction: nil, comment: "Previous", updatedAt: 2)] {
            saved.recordingReview = expected
            let edit = try XCTUnwrap(MacRecordingEdit(message: saved, target: target))
            var reply = saved
            let review = RecordingReview(correction: "Correction", comment: "", updatedAt: 3)
            reply.recordingReview = review
            reply.text = "Ignored response metadata"
            TaskSafetyRequestStub.reset(responseBody: try JSONEncoder().encode(MessageResponse(message: reply)))

            let confirmed = try await client.reviewRecording(edit, correction: "Correction", comment: "")
            XCTAssertEqual(confirmed, review)
            let request = try XCTUnwrap(TaskSafetyRequestStub.captured().only)
            XCTAssertEqual(request.method, "PATCH")
            XCTAssertEqual(request.path, "/api/threads/task-visible/messages/recorded/recording-review")
            let raw = try XCTUnwrap(request.body)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            XCTAssertEqual(Set(body.keys), ["recordingEdit"])
            let scope = try XCTUnwrap(body["recordingEdit"] as? [String: Any])
            var expectedKeys: Set<String> = ["expectedAt", "expectedPath", "correction", "comment"]
            if expected != nil { expectedKeys.insert("expectedReview") }
            XCTAssertEqual(Set(scope.keys), expectedKeys)
            XCTAssertEqual(scope["expectedAt"] as? Double, 1)
            XCTAssertEqual(scope["expectedPath"] as? String, "/api/attachments/one.wav")
            XCTAssertEqual(scope["correction"] as? String, "Correction")
            XCTAssertEqual(scope["comment"] as? String, "")
            if expected != nil {
                let review = try XCTUnwrap(scope["expectedReview"] as? [String: Any])
                XCTAssertEqual(Set(review.keys), ["updatedAt", "comment"])
                XCTAssertEqual(review["updatedAt"] as? Double, 2)
                XCTAssertEqual(review["comment"] as? String, "Previous")
            }
        }
    }

    func testScopedRecordingReviewRejectsMismatchedResponsesAndOtherOrigins() async throws {
        let origin = try HostOrigin("http://127.0.0.1:8810").url
        let target = MacComposerTarget(generation: UUID(), address: .init(
            host: .server(recordID: "host-record", hostID: "host", origin: origin),
            destination: .bot("bot"), threadId: "task-visible"
        ))
        var saved = Message(id: "recorded", role: .user, kind: .text, at: 1)
        saved.recording = .init(path: "/api/attachments/one.wav", transcript: "Original")
        let edit = try XCTUnwrap(MacRecordingEdit(message: saved, target: target))
        var good = saved
        good.recordingReview = .init(correction: "\u{E9}", comment: "", updatedAt: 2)
        var wrongAt = good
        wrongAt.at = 2
        var wrongWAV = good
        wrongWAV.recording?.path = "/api/attachments/other.wav"
        var wrongTextBytes = good
        wrongTextBytes.recordingReview?.correction = "e\u{301}"
        var wrongTimestamp = good
        wrongTimestamp.recordingReview?.updatedAt = -1

        for (status, reply) in [(200, wrongAt), (200, wrongWAV), (200, wrongTextBytes), (200, wrongTimestamp), (202, good), (302, good)] {
            TaskSafetyRequestStub.reset(statusCode: status,
                                        responseBody: try JSONEncoder().encode(MessageResponse(message: reply)))
            do {
                _ = try await client.reviewRecording(edit, correction: "\u{E9}", comment: "")
                XCTFail("Expected the request to reject an unconfirmed recording edit")
            } catch is APIError {
                XCTAssertEqual(TaskSafetyRequestStub.captured().count, 1)
            }
        }

        TaskSafetyRequestStub.reset()
        let otherHost = MacComposerTarget(generation: target.generation, address: .init(
            host: .thisMac(origin: try HostOrigin("http://127.0.0.1:8811").url),
            destination: .bot("bot"), threadId: "task-visible"
        ))
        let other = try XCTUnwrap(MacRecordingEdit(message: saved, target: otherHost))
        do {
            _ = try await client.reviewRecording(other, correction: "Correction", comment: "")
            XCTFail("Expected the request to stay on the captured host")
        } catch SavedHostError.differentOrigin {
            XCTAssertTrue(TaskSafetyRequestStub.captured().isEmpty)
        }
    }

    func testInterruptBindsTheDisplayedTask() async throws {
        try await client.interrupt(botId: "bot-1", threadId: "task-visible")

        let request = try XCTUnwrap(TaskSafetyRequestStub.captured().only)
        XCTAssertEqual(request.path, "/api/bots/bot-1/interrupt")
        XCTAssertEqual(try json(request.body), ["threadId": "task-visible"])
    }

    func testRoomInterruptBindsTheDisplayedTask() async throws {
        try await client.interrupt(groupId: "room-1", threadId: "room-task-visible")

        let request = try XCTUnwrap(TaskSafetyRequestStub.captured().only)
        XCTAssertEqual(request.path, "/api/groups/room-1/interrupt")
        XCTAssertEqual(try json(request.body), ["threadId": "room-task-visible"])
    }

    func testRoomInterruptConflictIsReturnedWithoutRetrying() async throws {
        TaskSafetyRequestStub.reset(
            statusCode: 409,
            responseBody: Data(#"{"error":"the channel switched tasks before it could be interrupted"}"#.utf8)
        )

        do {
            try await client.interrupt(groupId: "room-1", threadId: "stale-room-task")
            XCTFail("expected task conflict")
        } catch let error as APIError {
            XCTAssertTrue(error.isConflict)
        }
        XCTAssertEqual(TaskSafetyRequestStub.captured().count, 1)
    }

    func testLostSendResponseRetriesOnceWithTheSameIdempotencyKey() async throws {
        TaskSafetyRequestStub.reset(failFirstTransport: true)

        _ = try await client.send(
            text: "Run once",
            toBot: "bot-1",
            threadId: "task-visible",
            idempotencyKey: "stable-key"
        )

        let requests = TaskSafetyRequestStub.captured()
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests[0].body, requests[1].body)
        XCTAssertEqual(try json(requests[1].body)["idempotencyKey"], "stable-key")
    }

    func testSendCanSurfaceALostResponseWithoutASecondPost() async throws {
        let sends: [(String, (CompanionClient, String, String?) async throws -> SendMessageResult)] = [
            ("/api/bots/bot-1/messages", { client, requestID, nonce in
                try await client.send(
                    text: "Could have arrived", toBot: "bot-1", threadId: "active", idempotencyKey: requestID,
                    clientNonce: nonce, retryOnTransportFailure: false
                )
            }),
            ("/api/bots/bot-1/threads/retained/messages", { client, requestID, nonce in
                try await client.send(
                    text: "Could have arrived", toBot: "bot-1", otherThread: "retained", idempotencyKey: requestID,
                    clientNonce: nonce, retryOnTransportFailure: false
                )
            }),
            ("/api/groups/room-1/messages", { client, requestID, nonce in
                try await client.send(
                    text: "Could have arrived", toRoom: "room-1", threadId: "room-thread", idempotencyKey: requestID,
                    clientNonce: nonce, retryOnTransportFailure: false
                )
            }),
        ]
        for (path, send) in sends {
            let requestID = UUID().uuidString
            for nonce in [nil, requestID] {
                TaskSafetyRequestStub.reset(failFirstTransport: true)
                do {
                    _ = try await send(client, requestID, nonce)
                    XCTFail("expected the original transport error")
                } catch let error as APIError {
                    XCTAssertTrue(error.isAmbiguousSendFailure)
                }
                let request = try XCTUnwrap(TaskSafetyRequestStub.captured().only)
                let body = try json(request.body)
                XCTAssertEqual(request.path, path)
                XCTAssertEqual(body["idempotencyKey"], requestID)
                XCTAssertEqual(body["clientNonce"], nonce)
            }
        }
    }

    func testQueueCancellationRequiresAnAffirmativeReceipt() async throws {
        for receipt in [#"{"ok":true}"#, #"{"ok":false}"#, #"{}"#, "<html>Unavailable</html>"] {
            TaskSafetyRequestStub.reset(statusCode: 200, responseBody: Data(receipt.utf8))
            var confirmed = false
            do {
                try await client.cancelQueued(botId: "bot-1", queueId: "queue-a")
                confirmed = true
            } catch let error as APIError {
                guard case .transport = error else { return XCTFail("expected an unconfirmed cancellation") }
            }
            XCTAssertEqual(confirmed, receipt == #"{"ok":true}"#)
            let request = try XCTUnwrap(TaskSafetyRequestStub.captured().only)
            XCTAssertEqual(request.method, "DELETE")
            XCTAssertEqual(request.path, "/api/bots/bot-1/queue/queue-a")
        }
    }

    func testStopForQueuedMessagesSendsTheCapturedBotThreadAndQueueIDs() async throws {
        let origin = try XCTUnwrap(URL(string: "https://fixture.invalid"))
        let conversation = MacComposerTarget(generation: UUID(), address: MacComposerDraftAddress(
            host: .thisMac(origin: origin), destination: .bot("bot-a"), threadId: "retained-task"
        ))
        let target = try XCTUnwrap(MacQueuedThreadStopTarget(
            conversation: conversation, entries: [
                QueuedSend(queueId: "queue-a", text: "Wait"),
                QueuedSend(queueId: "queue-b", text: "Follow Up"),
            ],
            runningThreadID: "retained-task"
        ))
        TaskSafetyRequestStub.reset(
            statusCode: 200, responseBody: Data(#"{"ok":true,"stopped":true,"refused":false}"#.utf8)
        )
        try await client.stopTurnForQueuedMessages(target)

        let request = try XCTUnwrap(TaskSafetyRequestStub.captured().only)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.path, "/api/bots/bot-a/interrupt")
        let thread = try queuedStopThread(request.body)
        XCTAssertEqual(thread.id, "retained-task")
        XCTAssertEqual(thread.expectedQueueIds, ["queue-a", "queue-b"])
    }

    func testStopForQueuedMessagesDoesNotSendAnUnguardedRoomRequest() async throws {
        let origin = try XCTUnwrap(URL(string: "https://fixture.invalid"))
        let conversation = MacComposerTarget(generation: UUID(), address: MacComposerDraftAddress(
            host: .thisMac(origin: origin), destination: .room("room-a"), threadId: "room-thread"
        ))
        let target = try XCTUnwrap(MacQueuedThreadStopTarget(
            conversation: conversation, entries: [QueuedSend(queueId: "queue-a", text: "Wait")],
            runningThreadID: "room-thread"
        ))
        TaskSafetyRequestStub.reset(
            statusCode: 200, responseBody: Data(#"{"ok":true,"stopped":true,"refused":false}"#.utf8)
        )
        do {
            try await client.stopTurnForQueuedMessages(target)
            XCTFail("Expected guarded Stop to require a bot conversation")
        } catch let error as APIError {
            guard case .transport = error else { return XCTFail("expected a local rejection") }
        }
        XCTAssertTrue(TaskSafetyRequestStub.captured().isEmpty)
    }

    func testAnUnconfirmedQueueStopDoesNotRetryOrOmitTheThread() async throws {
        let origin = try XCTUnwrap(URL(string: "https://fixture.invalid"))
        let conversation = MacComposerTarget(generation: UUID(), address: MacComposerDraftAddress(
            host: .thisMac(origin: origin), destination: .bot("bot-a"), threadId: "thread-a"
        ))
        let target = try XCTUnwrap(MacQueuedThreadStopTarget(
            conversation: conversation, entries: [QueuedSend(queueId: "queue-a", text: "Wait")], runningThreadID: "thread-a"
        ))
        for (status, body) in [
            (200, #"{"ok":true,"stopped":false,"refused":true}"#),
            (400, #"{"error":"threadId must be a task id"}"#),
            (409, #"{"error":"The queued messages or their running turn changed."}"#),
        ] {
            TaskSafetyRequestStub.reset(statusCode: status, responseBody: Data(body.utf8))
            do {
                try await client.stopTurnForQueuedMessages(target)
                XCTFail("Expected an unconfirmed stop")
            } catch let error as APIError {
                switch error {
                case .transport: XCTAssertEqual(status, 200)
                case .status(let code, _): XCTAssertEqual(code, status)
                default: XCTFail("Expected an unconfirmed stop")
                }
            }
            let request = try XCTUnwrap(TaskSafetyRequestStub.captured().only)
            let thread = try queuedStopThread(request.body)
            XCTAssertEqual(thread.id, "thread-a")
            XCTAssertEqual(thread.expectedQueueIds, ["queue-a"])
        }
    }

    func testRoomSendKeepsTheHostsExplicitIgnoredReceipt() async throws {
        TaskSafetyRequestStub.reset(
            statusCode: 200, responseBody: Data(#"{"ok":true,"ignored":"self_echo"}"#.utf8)
        )
        let receipt = try await client.send(
            text: "same as the recent reply", toRoom: "room-1", threadId: "thread-a", idempotencyKey: "same-text"
        )
        XCTAssertEqual(receipt.ok, true)
        XCTAssertEqual(receipt.ignored, "self_echo")
        XCTAssertEqual(TaskSafetyRequestStub.captured().count, 1)
    }

    func testTaskConflictIsReturnedWithoutRetryingTheAction() async throws {
        TaskSafetyRequestStub.reset(
            statusCode: 409,
            responseBody: Data(#"{"error":"the bot switched tasks before it could receive the message"}"#.utf8)
        )

        do {
            _ = try await client.send(
                text: "Wrong task must stay untouched",
                toBot: "bot-1",
                threadId: "stale-task",
                idempotencyKey: "conflict-key"
            )
            XCTFail("expected task conflict")
        } catch let error as APIError {
            XCTAssertTrue(error.isConflict)
        }
        XCTAssertEqual(TaskSafetyRequestStub.captured().count, 1)
    }

    private func json(_ body: Data?) throws -> [String: String] {
        let data = try XCTUnwrap(body)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
    }

    private func hostedRoomFixture() -> Room {
        var room = Room(id: "room-1", threadId: "room-thread", name: "Room", memberIds: ["bot-b", "bot-a"],
                        defaultResponder: .init(kind: "mentions"), bulletin: "", unread: false, createdAt: 1_000)
        room.supportsScopedRoomEdits = true
        return room
    }

    private func hostedRoomBotFixture() throws -> Bot {
        let json = """
        {"id":"bot-b","threadId":"bot-thread","name":"Fixture","title":"","description":"",
         "notifications":false,"color":"","unread":false,"modelSelection":{"instanceId":"codex","model":"fixture"},
         "createdAt":1000}
        """
        return try JSONDecoder().decode(Bot.self, from: Data(json.utf8))
    }

    private func stubHostedRoomReply(_ room: Room) throws {
        struct Reply: Encodable { let group: Room }
        TaskSafetyRequestStub.reset(responseBody: try JSONEncoder().encode(Reply(group: room)))
    }

    private func assertHostedRoomEdit(
        _ fields: [String: Any], file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let request = try XCTUnwrap(TaskSafetyRequestStub.captured().only, file: file, line: line)
        XCTAssertEqual(request.method, "PATCH", file: file, line: line)
        XCTAssertEqual(request.path, "/api/groups/room-1", file: file, line: line)
        let body = try XCTUnwrap(request.body, file: file, line: line)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? NSDictionary, file: file, line: line)
        XCTAssertEqual(object, ["roomEdit": fields] as NSDictionary, file: file, line: line)
    }

    private struct GuardedStopThread: Decodable {
        let id: String
        let expectedQueueIds: [String]
    }

    private func queuedStopThread(_ body: Data?) throws -> GuardedStopThread {
        struct Request: Decodable { let threadId: GuardedStopThread }
        return try JSONDecoder().decode(Request.self, from: XCTUnwrap(body)).threadId
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
