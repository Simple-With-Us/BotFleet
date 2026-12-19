import Foundation
import XCTest
@testable import CompanionCore

final class HostedRoomReplyTests: XCTestCase {
    private let requestID = "9a7ce8c4-6220-4731-9c2a-138a9cf68344"
    private let replyText = "Continue from here"

    func testRoomFramesMoveTheSelectionAndHideQuotesAfterABranchSwitch() throws {
        let (room, original, source, leaf) = try fixture()
        var state = original
        let target = try XCTUnwrap(HostedMessageReply.Index(room: room, state: state).target(for: source))
        let accepted = receipt(for: target, text: replyText)
        state.apply(.message(threadId: room.threadId, message: accepted))
        let visible = [source, leaf, accepted]
        XCTAssertEqual(state.rooms.first?.activeLeafId, accepted.id)
        XCTAssertFalse(target.isCurrent(room: state.rooms[0], state: state))
        XCTAssertEqual(state.replyLinks(forThread: room.threadId, visible: visible).link(for: accepted)?.sourceID, source.id)
        state.apply(.thread(threadId: room.threadId, activeLeafId: leaf.id))
        XCTAssertNil(state.replyLinks(forThread: room.threadId, visible: visible).link(for: accepted))
        state.apply(.message(threadId: room.threadId, message: accepted))
        XCTAssertEqual(state.rooms.first?.activeLeafId, leaf.id)
        var changed = room
        changed.memberIds.reverse()
        state.apply(.room(changed))
        XCTAssertFalse(target.isCurrent(room: changed, state: state))
    }

    func testSelectionCapturesTheCurrentRoomBranchAndOrderedParticipants() throws {
        let (room, state, source, leaf) = try fixture()
        let reply = try XCTUnwrap(HostedMessageReply.Index(room: room, state: state).target(for: source))

        XCTAssertEqual(reply.roomID, room.id)
        XCTAssertEqual(reply.threadID, room.threadId)
        XCTAssertEqual(reply.sourceID, source.id)
        XCTAssertEqual(reply.leafID, leaf.id)
        XCTAssertTrue(reply.isCurrent(room: room, state: state))

        var reordered = room
        reordered.memberIds.reverse()
        var changed = state
        changed.rooms = [reordered]
        XCTAssertFalse(reply.isCurrent(room: reordered, state: changed))
    }

    func testSelectionRequiresCapabilityAnIdleUserRoomAndExactLeaf() throws {
        let (room, state, source, _) = try fixture()
        func rejected(_ changedRoom: Room) {
            var changed = state
            changed.rooms = [changedRoom]
            XCTAssertNil(HostedMessageReply.Index(room: changedRoom, state: changed).target(for: source))
        }

        var changed = room
        changed.supportsScopedRoomReplies = nil
        rejected(changed)
        changed.supportsScopedRoomReplies = false
        rejected(changed)
        changed = room
        changed.activeLeafId = "missing-leaf"
        rejected(changed)
        changed = room
        changed.activeLeafId = nil
        rejected(changed)
        changed = room
        changed.dm = true
        rejected(changed)
        changed = room
        changed.working = true
        rejected(changed)
        changed = room
        changed.roomEditsBlocked = true
        rejected(changed)
    }

    func testChangedRoomIdentityResponderAndSourceInvalidateSelection() throws {
        let (room, state, source, leaf) = try fixture()
        let reply = try XCTUnwrap(HostedMessageReply.Index(room: room, state: state).target(for: source))
        var changed = state
        var live = room

        live.defaultResponder = .init(kind: "everyone")
        changed.rooms = [live]
        XCTAssertFalse(reply.isCurrent(room: live, state: changed))

        live = room
        live.createdAt += 1
        changed.rooms = [live]
        XCTAssertFalse(reply.isCurrent(room: live, state: changed))

        live = room
        live.activeLeafId = source.id
        changed.rooms = [live]
        XCTAssertFalse(reply.isCurrent(room: live, state: changed))

        var edited = source
        edited.text = "Changed after selection"
        changed.rooms = [room]
        changed.messages[room.threadId] = [edited, leaf]
        XCTAssertFalse(reply.isCurrent(room: room, state: changed))
    }

    func testDuplicateMessageOrRoomOwnershipCannotSelectAQuote() throws {
        let (room, original, source, leaf) = try fixture()
        var state = original
        var duplicate = source
        duplicate.text = "Different content with the same ID"
        state.messages[room.threadId] = [source, duplicate, leaf]
        XCTAssertNil(HostedMessageReply.Index(room: room, state: state).target(for: source))

        state = original
        var other = room
        other.id = "another-room"
        state.rooms.append(other)
        XCTAssertNil(HostedMessageReply.Index(room: room, state: state).target(for: source))
    }

    func testReceiptRequiresOneExactPersistedReplyAndOriginalRoom() throws {
        let (room, original, source, leaf) = try fixture()
        let reply = try XCTUnwrap(HostedMessageReply.Index(room: room, state: original).target(for: source))
        let accepted = receipt(for: reply, text: replyText)
        var state = original
        state.messages[room.threadId] = [source, leaf, accepted]
        XCTAssertTrue(reply.wasAccepted(room: room, state: state, requestID: requestID, text: replyText))
        XCTAssertFalse(reply.wasAccepted(room: room, state: state, requestID: requestID, text: "Other text"))

        var next = Message(id: "next-leaf", role: .bot, kind: .text, at: 4)
        next.text = "Answer"
        next.parentId = accepted.id
        var moved = room
        moved.activeLeafId = next.id
        state.rooms = [moved]
        state.messages[room.threadId] = [source, leaf, accepted, next]
        XCTAssertFalse(reply.isCurrent(room: moved, state: state))
        XCTAssertTrue(reply.wasAccepted(room: moved, state: state, requestID: requestID, text: replyText))

        var wrongRoom = moved
        wrongRoom.memberIds.reverse()
        state.rooms = [wrongRoom]
        XCTAssertFalse(reply.wasAccepted(room: wrongRoom, state: state, requestID: requestID, text: replyText))
        state.rooms = [moved]

        var wrongSource = accepted
        wrongSource.replyToId = leaf.id
        state.messages[room.threadId] = [source, leaf, wrongSource, next]
        XCTAssertFalse(reply.wasAccepted(room: moved, state: state, requestID: requestID, text: replyText))

        var wrongParent = accepted
        wrongParent.parentId = source.id
        state.messages[room.threadId] = [source, leaf, wrongParent, next]
        XCTAssertFalse(reply.wasAccepted(room: moved, state: state, requestID: requestID, text: replyText))

        var edited = source
        edited.text = "Edited source"
        state.messages[room.threadId] = [edited, leaf, accepted, next]
        XCTAssertFalse(reply.wasAccepted(room: moved, state: state, requestID: requestID, text: replyText))
    }

    func testDuplicateReceiptsAndPendingRowsAreAmbiguous() throws {
        let (room, original, source, leaf) = try fixture()
        let reply = try XCTUnwrap(HostedMessageReply.Index(room: room, state: original).target(for: source))
        let accepted = receipt(for: reply, text: replyText)
        var state = original
        var duplicate = accepted
        duplicate.id = "another-reply"
        state.messages[room.threadId] = [source, leaf, accepted, duplicate]
        XCTAssertFalse(reply.wasAccepted(room: room, state: state, requestID: requestID, text: replyText))

        var queued = accepted
        queued.queued = true
        state.messages[room.threadId] = [source, leaf, queued]
        XCTAssertFalse(reply.wasAccepted(room: room, state: state, requestID: requestID, text: replyText))

        state.messages[room.threadId] = [source, leaf]
        state.rememberPendingSend(threadId: room.threadId, id: accepted.id, text: replyText,
                                  queued: false, clientNonce: requestID)
        XCTAssertFalse(reply.wasAccepted(room: room, state: state, requestID: requestID, text: replyText))
    }

    #if canImport(Darwin)
    func testSendUsesOneExactScopedRoomRequest() async throws {
        let (room, state, source, _) = try fixture()
        let reply = try XCTUnwrap(HostedMessageReply.Index(room: room, state: state).target(for: source))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RoomReplyRequest.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let client = CompanionClient(connection: Connection(name: "Fixture", host: "127.0.0.1", port: 8810),
                                     token: "fixture-only", session: session)
        RoomReplyRequest.reset()

        let response = try await client.sendReply(text: replyText, to: reply, requestID: requestID)

        XCTAssertTrue(response.ok == true)
        XCTAssertEqual(response.threadId, room.threadId)
        XCTAssertEqual(response.messageId, "accepted-message")
        XCTAssertEqual(RoomReplyRequest.captured().count, 1)
        let capture = try XCTUnwrap(RoomReplyRequest.captured().first)
        XCTAssertEqual(capture.method, "POST")
        XCTAssertEqual(capture.path, "/api/groups/room-one/messages")
        XCTAssertEqual(capture.authorization, "Bearer fixture-only")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: capture.body) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["roomReply"])
        let scoped = try XCTUnwrap(body["roomReply"] as? [String: Any])
        XCTAssertEqual(Set(scoped.keys), ["text", "threadId", "replyToId", "expectedReplyLeafId",
                                          "idempotencyKey", "expectedMemberIds", "expectedResponder",
                                          "expectedCreatedAt", "expectedSourceSHA256"])
        XCTAssertEqual(scoped["text"] as? String, replyText)
        XCTAssertEqual(scoped["threadId"] as? String, room.threadId)
        XCTAssertEqual(scoped["replyToId"] as? String, source.id)
        XCTAssertEqual(scoped["expectedReplyLeafId"] as? String, "leaf-one")
        XCTAssertEqual(scoped["idempotencyKey"] as? String, requestID)
        XCTAssertEqual(scoped["expectedMemberIds"] as? [String], ["bot-b", "bot-a"])
        XCTAssertEqual(scoped["expectedResponder"] as? [String: String], ["kind": "mentions"])
        XCTAssertEqual(scoped["expectedCreatedAt"] as? Double, 1_000)
        XCTAssertEqual(scoped["expectedSourceSHA256"] as? String,
                       "cd1ba2437d9171bb06891b2b2f71787e6db1eb81006f4147721355a63668a83d")
        XCTAssertEqual(RoomReplyRequest.captured().count, 1)
    }
    #endif

    private func fixture() throws -> (Room, CompanionState, Message, Message) {
        let room = try JSONDecoder().decode(Room.self, from: Data("""
        {"id":"room-one","threadId":"room-thread","name":"Fixture","memberIds":["bot-b","bot-a"],
         "defaultResponder":{"kind":"mentions"},"bulletin":"","unread":false,"createdAt":1000,
         "dm":false,"working":false,"roomEditsBlocked":false,"supportsScopedRoomReplies":true,
         "activeLeafId":"leaf-one"}
        """.utf8))
        var source = Message(id: "source-one", role: .user, kind: .text, at: 1)
        source.text = "Question from the user"
        var leaf = Message(id: "leaf-one", role: .bot, kind: .text, at: 2)
        leaf.text = "Answer"
        leaf.parentId = source.id
        var state = CompanionState()
        state.rooms = [room]
        state.messages[room.threadId] = [source, leaf]
        return (room, state, source, leaf)
    }

    private func receipt(for reply: HostedMessageReply, text: String) -> Message {
        var message = Message(id: "accepted-message", role: .user, kind: .text, at: 3)
        message.clientNonce = requestID
        message.parentId = reply.leafID
        message.replyToId = reply.sourceID
        message.text = text
        return message
    }
}

#if canImport(Darwin)
private final class RoomReplyRequest: URLProtocol {
    struct Capture {
        let method: String?
        let path: String
        let authorization: String?
        let body: Data
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var captures: [Capture] = []

    static func reset() { lock.withLock { captures = [] } }
    static func captured() -> [Capture] { lock.withLock { captures } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { return }
        let body = Self.readBody(from: request) ?? Data()
        Self.lock.withLock {
            Self.captures.append(Capture(method: request.httpMethod, path: url.path,
                                         authorization: request.value(forHTTPHeaderField: "Authorization"), body: body))
        }
        let response = HTTPURLResponse(url: url, statusCode: 202, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("""
        {"ok":true,"threadId":"room-thread","messageId":"accepted-message",
         "clientNonce":"9a7ce8c4-6220-4731-9c2a-138a9cf68344","replyToId":"source-one"}
        """.utf8))
        client?.urlProtocolDidFinishLoading(self)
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
#endif
