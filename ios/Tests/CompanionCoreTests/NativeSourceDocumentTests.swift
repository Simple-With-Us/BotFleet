import Foundation
import Testing
@testable import CompanionCore

@Suite(.serialized)
struct NativeSourceDocumentTests {
    @Test @MainActor func previewsOnlyTheExactSavedUserMessageAndKeepsLargeDownloadsAvailable() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("native-source-document-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let database = try DatabaseService(path: directory.appendingPathComponent("store.sqlite").path)
        let threadId = "thread-source"
        let messageId = "message-source"
        let largeMessageId = "message-large-source"
        let botId = "bot-source"
        let botJSON = """
        {"id":"\(botId)","threadId":"\(threadId)","name":"Fixture","title":"Assistant","description":"",
         "notifications":false,"color":"#3366ff","unread":false,
         "modelSelection":{"instanceId":"fixture","model":"fixture"},"createdAt":1}
        """
        try await database.upsertBot(.init(id: botId, name: "Fixture", threadId: threadId, createdAt: 1, rawJSON: botJSON))
        try await database.upsertThread(.init(id: threadId, title: "Assistant", botId: botId, createdAt: 1, updatedAt: 1))

        let store = NativeMacChatAttachmentStore(directory: directory.appendingPathComponent("attachments", isDirectory: true))
        let smallBytes = Data("saved source document".utf8)
        let largeBytes = Data(repeating: 65, count: DocumentFeedbackAttachment.maxBytes + 1)
        let batch = try await store.save([
            PendingChatAttachment(name: "source.txt", mime: "text/plain", data: smallBytes),
            PendingChatAttachment(name: "large.txt", mime: "text/plain", data: largeBytes),
        ])
        let small = try #require(batch.attachments.first)
        let large = try #require(batch.attachments.dropFirst().first)
        let smallFilename = URL(fileURLWithPath: small.path).lastPathComponent
        let largeFilename = URL(fileURLWithPath: large.path).lastPathComponent
        let smallPrompt = ChatAttachments.composeMessage(text: "Please read this", attachments: [small])
        let largePrompt = ChatAttachments.composeMessage(text: "Please read this", attachments: [large])
        try await database.insertMessage(.init(
            id: messageId, threadId: threadId, role: "user", content: smallPrompt, createdAt: 2
        ))
        try await database.insertMessage(.init(
            id: largeMessageId, threadId: threadId, role: "user", content: largePrompt, createdAt: 3
        ))
        try await database.insertMessage(.init(
            id: "message-different", threadId: threadId, role: "user", content: "A different saved message", createdAt: 4
        ))

        let preview = try await database.messageAttachment(
            threadId: threadId, messageId: messageId, filename: smallFilename, documentPrompt: smallPrompt
        )
        #expect(preview?.data == smallBytes)
        #expect(preview?.mime == "text/plain")
        #expect(try await database.messageAttachment(
            threadId: threadId, messageId: messageId, filename: smallFilename,
            documentPrompt: smallPrompt + " stale"
        ) == nil)
        #expect(try await database.messageAttachment(
            threadId: threadId, messageId: "message-different", filename: smallFilename,
            documentPrompt: smallPrompt
        ) == nil)

        var progressSamples: [Int] = []
        do {
            _ = try await database.messageAttachment(
                threadId: threadId, messageId: largeMessageId, filename: largeFilename,
                documentPrompt: largePrompt
            ) { received, _ in progressSamples.append(received) }
            Issue.record("An oversized source preview should fail before reading the attachment.")
        } catch DocumentFeedbackError.tooLarge {
            #expect(progressSamples.isEmpty)
        }

        let ordinaryDownload = try await database.messageAttachment(
            threadId: threadId, messageId: largeMessageId, filename: largeFilename
        )
        #expect(ordinaryDownload?.data == largeBytes)
        #expect(ordinaryDownload?.mime == "text/plain")
    }
}
