import Foundation
import Testing
@testable import CompanionCore

struct MacConversationImageGalleryTests {
    private let name = "6ed0427d-39d9-4bab-9ad5-49a6c38fc624.png"

    @Test func preservesTheExactMessageAndOccurrenceWhenEarlierRowsAreLoaded() {
        let path = "/fixture/attachments/\(name)"
        var first = Message(id: "first", role: .user, kind: .text, at: 1)
        first.text = """
        <attached-image path="https://example.invalid/attachments/\(name)" />
        <attached-image path="\(path)" />
        <attached-image path="\(path)" />
        """
        var screenshot = Message(id: "screen", role: .bot, kind: .screen, at: 2)
        screenshot.hasImage = true
        var latest = first
        latest.id = "latest"
        var queued = latest
        queued.id = "queue-id"
        queued.queueId = queued.id

        let before = ConversationImage.ordered(in: [latest, queued], includesHostedImages: true)
        let after = ConversationImage.ordered(in: [first, screenshot, latest, queued], includesHostedImages: true)
        #expect(before.map(\.id) == [
            .init(messageID: "latest", origin: .attachment(position: 1, path: path)),
            .init(messageID: "latest", origin: .attachment(position: 2, path: path)),
        ])
        #expect(after.map(\.id) == [
            .init(messageID: "first", origin: .attachment(position: 1, path: path)),
            .init(messageID: "first", origin: .attachment(position: 2, path: path)),
            .init(messageID: "screen", origin: .screenshot),
        ] + before.map(\.id))
    }

    @Test func rejectsUnregisteredPathsAndKeepsInlineScreensWithoutAHarness() {
        #expect(ConversationImage.attachmentFetchPath("/fixture/attachments/\(name)") == "/api/attachments/\(name)")
        #expect(ConversationImage.attachmentFetchPath("C:\\BotFleet\\attachments\\\(name)") == "/api/attachments/\(name)")
        for path in [
            "https://example.invalid/attachments/\(name)", "//example/attachments/\(name)",
            "/fixture/../attachments/\(name)", "/fixture/photos/\(name)", "/fixture/attachments/logo.png",
        ] {
            #expect(ConversationImage.attachmentFetchPath(path) == nil)
        }

        var inline = Message(id: "inline", role: .bot, kind: .screen, at: 1)
        inline.png = "cGljdHVyZQ=="
        var hosted = Message(id: "hosted", role: .bot, kind: .screen, at: 2)
        hosted.hasImage = true
        var unsafeID = inline
        unsafeID.id = "wrong/message"
        #expect(ConversationImage.ordered(in: [inline, hosted, unsafeID], includesHostedImages: false).map(\.id) == [
            .init(messageID: "inline", origin: .screenshot),
        ])
    }
}
