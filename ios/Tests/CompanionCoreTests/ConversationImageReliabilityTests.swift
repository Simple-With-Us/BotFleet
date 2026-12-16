import Foundation
import XCTest
@testable import CompanionCore

final class ConversationImageReliabilityTests: XCTestCase {
    private let image = "/fixture/attachments/6ed0427d-39d9-4bab-9ad5-49a6c38fc624.png"

    func testGalleryUsesTranscriptOrderAndKeepsRepeatedAttachmentOccurrencesDistinct() {
        var old = Message(id: "first", role: .user, kind: .text, at: 1)
        old.text = "<attached-image path=\"\(image)\" />\n<attached-image path=\"\(image)\" />"
        var inline = Message(id: "screen", role: .bot, kind: .screen, at: 2)
        inline.png = "cGljdHVyZQ=="
        var newest = Message(id: "latest", role: .bot, kind: .text, at: 3)
        newest.text = old.text
        var pending = newest
        pending.id = "pending"
        pending.queueId = "pending"
        let rows = [old, inline, newest, pending]

        let hosted = ConversationImage.ordered(in: rows, includesHostedImages: true).map(\.id)
        XCTAssertEqual(hosted, [
            .init(messageID: "first", origin: .attachment(position: 0, path: image)),
            .init(messageID: "first", origin: .attachment(position: 1, path: image)),
            .init(messageID: "screen", origin: .screenshot),
            .init(messageID: "latest", origin: .attachment(position: 0, path: image)),
            .init(messageID: "latest", origin: .attachment(position: 1, path: image)),
        ])
        XCTAssertEqual(ConversationImage.ordered(in: rows, includesHostedImages: false).map(\.id), [
            .init(messageID: "screen", origin: .screenshot),
        ])
    }

    func testPreviewsUseRegisteredAttachmentNamesAndNeverUseURLOrTraversal() {
        let name = "6ed0427d-39d9-4bab-9ad5-49a6c38fc624.png"
        XCTAssertEqual(ConversationImage.attachmentFetchPath(image), "/api/attachments/\(name)")
        XCTAssertEqual(ConversationImage.attachmentFetchPath("C:\\BotFleet\\attachments\\\(name)"), "/api/attachments/\(name)")
        for path in ["https://example.invalid/attachments/\(name)", "//example/attachments/\(name)",
                     "/fixture/../attachments/\(name)", "/fixture/photos/\(name)", "/fixture/attachments/logo.png"] {
            XCTAssertNil(ConversationImage.attachmentFetchPath(path))
        }
    }

    func testLocalFileCopyScopeSurvivesRestoringTheAttachmentDraft() throws {
        let source = try XCTUnwrap(PendingChatAttachment.LocalSource(
            fileURL: URL(fileURLWithPath: "/Users/example/Selected Notes.txt"), context: "local/room/alpha"
        ))
        let item = PendingChatAttachment(name: "Selected Notes.txt", mime: "text/plain", data: Data([65]), localSource: source)
        let restored = ComposerSendRecovery.restoredQueuedAttachments(current: [], restored: [item])
        XCTAssertEqual(restored.first?.localSource?.path(in: "local/room/alpha"), "/Users/example/Selected Notes.txt")
        XCTAssertNil(restored.first?.localSource?.path(in: "remote/room/alpha"))
        XCTAssertNil(restored.first?.localSource?.path(in: "local/room/beta"))
        XCTAssertNil(PendingChatAttachment.LocalSource(
            fileURL: try XCTUnwrap(URL(string: "https://example.invalid/notes.txt")), context: "local/room/alpha"
        ))
    }

    func testDeepSeekReadThrottleUsesOnlyAnExactProviderStatus() throws {
        let decoder = JSONDecoder()
        let quota = try decoder.decode(QuotasSnapshot.self, from: Data(#"{"deepseek":{"availability":"unknown","httpStatus":429}}"#.utf8))
        XCTAssertEqual(quota.deepseek?.isReadRateLimited, true)
        XCTAssertNil(quota.deepseek?.balanceUsd)
        XCTAssertEqual(quota.deepseek?.availability, "unknown")
        XCTAssertTrue(DeepSeekBalance(error: "HTTP 429").isReadRateLimited)
        XCTAssertFalse(DeepSeekBalance(error: "HTTP 429", httpStatus: 503).isReadRateLimited)
        XCTAssertFalse(DeepSeekBalance(error: "account reference 429").isReadRateLimited)
    }
}
