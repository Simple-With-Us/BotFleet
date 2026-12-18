import Foundation
import Testing
@testable import CompanionCore

@Suite("Native Mac Reply Persistence")
struct NativeReplyPersistenceTests {
    private let botID = "bot-a"
    private let threadID = "thread-a"
    private let sourceID = "quote"
    private let requestID = "12345678-ABcd-4123-8Def-123456789abc"

    @Test("The raw reply and its quote correlation survive reopening and exact retry")
    func persistsReplyReceipt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("messages.sqlite").path
        let database = try await makeStore(path: path)
        let body = "A cafe\u{301} reply\nWith another line"
        let request = try await makeRequest(database, text: body)

        #expect(request.messageID == "mac-reply-\(requestID)")
        #expect(try await database.hasStoredNativeMacReply(request) == false)
        try #require(try await claim(request, on: database) == .stored)

        let reopened = try DatabaseService(path: path)
        let record = try #require(try await reopened.loadMessage(id: request.messageID))
        #expect(record.threadId == threadID)
        #expect(record.content.utf8.elementsEqual(body.utf8))
        #expect(record.activeLeafId == nil)
        let projected = try #require(try await NativeDesktopFleetSource(database: reopened).snapshot().fleet.bots.first?.messages?.last)
        #expect(projected.id == request.messageID)
        #expect(projected.text?.utf8.elementsEqual(body.utf8) == true)
        #expect(projected.replyToId == sourceID)
        #expect(projected.clientNonce == requestID)
        #expect(projected.parentId == nil)
        #expect(try await reopened.hasStoredNativeMacReply(request))

        #expect(try await claim(request, on: reopened) == .duplicate)

        let changedBody = try #require(NativeMacReplyRequest(
            reply: request.reply, text: body.precomposedStringWithCanonicalMapping, requestID: requestID
        ))
        #expect(try await reopened.hasStoredNativeMacReply(changedBody) == false)
        #expect(try await claim(changedBody, on: reopened) == .invalidMessageId)

        let changedLeaf = try await makeRequest(reopened, text: body)
        #expect(try await claim(changedLeaf, on: reopened) == .invalidMessageId)
        #expect(try await reopened.hasStoredNativeMacReply(changedLeaf) == false)
        #expect(try await reopened.loadMessage(id: request.messageID) == record)
    }

    enum ConversationChange: CaseIterable, Sendable {
        case laterMessage, changedQuote, queuedQuote, unknownQuoteRole, differentOwner
        case archived, hidden, off, busy, queuedSend, importedParent, importedLeaf
    }

    @Test("A stale or unavailable conversation leaves no reply or receipt", arguments: ConversationChange.allCases)
    func refusesUnavailableConversation(change: ConversationChange) async throws {
        let database = try await makeStore()
        let request = try await makeRequest(database)
        switch change {
        case .laterMessage:
            // Same timestamp as the existing leaf. The ID orders this row later.
            try await database.insertMessage(.init(id: "new-leaf", threadId: threadID, role: "assistant", content: "Later", createdAt: 20))
        case .changedQuote:
            try await database.insertMessage(.init(id: sourceID, threadId: threadID, role: "assistant", content: "Café", createdAt: 10))
        case .queuedQuote:
            try await database.insertMessage(.init(
                id: sourceID, threadId: threadID, role: "assistant", content: "Cafe\u{301}", createdAt: 10,
                metadataJSON: #"{"queued":true}"#
            ))
        case .unknownQuoteRole:
            try await database.insertMessage(.init(id: sourceID, threadId: threadID, role: "unknown", content: "Cafe\u{301}", createdAt: 10))
        case .differentOwner:
            try await saveBot(on: database, id: "other-bot", thread: "other-thread")
            try await database.upsertThread(.init(id: threadID, title: "Ava", botId: "other-bot", createdAt: 1, updatedAt: 20))
        case .archived:
            _ = try await database.setDesktopThreadArchived(botId: botID, threadId: threadID, expectedArchivedAt: nil, archived: true)
        case .hidden:
            try await saveBot(on: database, fields: ["hidden": true])
        case .off:
            try await saveBot(on: database, fields: ["off": true])
        case .busy:
            try await saveBot(on: database, fields: ["busy": true])
        case .queuedSend:
            _ = try await database.enqueueNativeMacSend(
                submissionID: UUID(), botId: botID, threadId: threadID,
                text: "Waiting", prompt: "Waiting", attachmentCount: 0, digest: "fixture"
            )
        case .importedParent:
            try await database.insertMessage(.init(
                id: "imported-parent", threadId: threadID, role: "user", content: "Imported", createdAt: 5,
                metadataJSON: #"{"parentId":"another-branch"}"#
            ))
        case .importedLeaf:
            try await database.insertMessage(.init(
                id: "imported-leaf", threadId: threadID, role: "user", content: "Imported", createdAt: 5,
                activeLeafId: sourceID
            ))
        }

        let before = try await database.loadThread(id: threadID)
        #expect(try await claim(request, on: database) == .conversationUnavailable)
        #expect(try await database.loadThread(id: threadID) == before)
        #expect(try await database.loadMessage(id: request.messageID) == nil)
        #expect(try await database.hasStoredNativeMacReply(request) == false)
    }

    @Test("The reply ID is reserved and matching display metadata alone does not count as a receipt")
    func refusesReservedIDAndUnrelatedRow() async throws {
        let database = try await makeStore()
        let request = try await makeRequest(database)
        let unrelated = MessageRecord(
            id: request.messageID, threadId: threadID, role: "user", content: request.text, createdAt: 5,
            metadataJSON: #"{"replyToId":"\#(sourceID)","clientNonce":"\#(requestID)"}"#
        )
        #expect(try await database.claimCompanionPrompt(unrelated, botId: botID, roomId: nil) == .invalidMessageId)
        #expect(try await database.loadMessage(id: request.messageID) == nil)

        try await database.insertMessage(unrelated)
        #expect(try await claim(request, on: database) == .invalidMessageId)
        #expect(try await database.hasStoredNativeMacReply(request) == false)
        #expect(try await database.loadMessage(id: request.messageID) == unrelated)
    }

    @Test("Closed authorization rolls back before the reply is accepted")
    func closedAuthorizationLeavesNoReceipt() async throws {
        let database = try await makeStore()
        let request = try await makeRequest(database)
        let authorization = NativeMacQueueAuthorization()
        authorization.invalidate()
        await #expect(throws: CancellationError.self) {
            _ = try await database.claimNativeMacReply(request, model: "sonnet", authorization: authorization)
        }
        #expect(try await database.loadMessage(id: request.messageID) == nil)
        #expect(try await claim(request, on: database) == .stored)
    }

    private func makeStore(path: String = ":memory:") async throws -> DatabaseService {
        let database = try DatabaseService(path: path)
        try await saveBot(on: database)
        try await database.upsertThread(.init(id: threadID, title: "Ava", botId: botID, createdAt: 1, updatedAt: 1))
        try await database.insertMessage(.init(id: sourceID, threadId: threadID, role: "assistant", content: "Cafe\u{301}", createdAt: 10))
        try await database.insertMessage(.init(id: "leaf", threadId: threadID, role: "assistant", content: "Current leaf", createdAt: 20))
        return database
    }

    private func saveBot(
        on database: DatabaseService, id: String? = nil, thread: String? = nil, fields: [String: Any] = [:]
    ) async throws {
        let id = id ?? botID
        let thread = thread ?? threadID
        let values: [String: Any] = [
            "id": id, "threadId": thread, "name": "Ava", "title": "Assistant", "description": "",
            "notifications": false, "color": "#3366ff", "unread": false,
            "modelSelection": ["instanceId": "claude", "model": "sonnet"], "createdAt": 1
        ]
        let json = try JSONSerialization.data(withJSONObject: values.merging(fields) { _, field in field })
        try await database.upsertBot(.init(id: id, name: "Ava", threadId: thread, createdAt: 1, rawJSON: String(decoding: json, as: UTF8.self)))
    }

    private func makeRequest(_ database: DatabaseService, text: String = "My reply") async throws -> NativeMacReplyRequest {
        let fleet = try await NativeDesktopFleetSource(database: database).snapshot().fleet
        var state = CompanionState()
        state.hydrate(fleet)
        let bot = try #require(fleet.bots.first)
        let message = try #require(state.messages[threadID]?.first { $0.id == sourceID })
        let reply = try #require(NativeMessageReply.Index(bot: bot, state: state).target(for: message))
        return try #require(NativeMacReplyRequest(reply: reply, text: text, requestID: requestID))
    }

    private func claim(_ request: NativeMacReplyRequest, on database: DatabaseService) async throws -> DatabaseService.CompanionPromptClaim {
        try await database.claimNativeMacReply(request, model: "sonnet", authorization: NativeMacQueueAuthorization())
    }
}
