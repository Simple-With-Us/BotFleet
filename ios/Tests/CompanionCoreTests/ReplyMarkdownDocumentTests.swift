import Foundation
import XCTest
@testable import CompanionCore

final class ReplyMarkdownDocumentTests: XCTestCase {
    func testPreservesExactSourceIncludingFenceUnicodeAndNewlines() throws {
        let text = "  ## Cafe\u{301} 🧪\r\n\r\n"
            + "````markdown\r\n```swift\r\n  let value = \"世界\"\r\n```\r\n````\r\n"
            + "[Example](https://example.test/guide)  \r\n"
        let snapshot = try XCTUnwrap(ReplyMarkdownDocument(message: row(text: text)))
        XCTAssertEqual(snapshot.bytes, Data(text.utf8))
    }

    func testFilenameDoesNotDependOnUntrustedReplyOrIdentifiers() throws {
        var message = row(text: "# ../../somewhere\r\n<script>example</script>\r\n")
        message.id = "../../folder/override"
        let document = try XCTUnwrap(ReplyMarkdownDocument(message: message))
        XCTAssertEqual(ReplyMarkdownDocument.filename, "Bot Reply.md")
        XCTAssertEqual(document.bytes, Data(try XCTUnwrap(message.text).utf8))
    }

    func testIneligibleMessagesDoNotOfferAnExport() {
        let otherRoles: [Message.Role] = [.user, .system]
        for role in otherRoles {
            XCTAssertFalse(ReplyMarkdownDocument.canSave(row(role: role)))
        }
        let otherKinds: [Message.Kind] = [.activity, .options, .screen, .unknown]
        for kind in otherKinds {
            XCTAssertFalse(ReplyMarkdownDocument.canSave(row(kind: kind)))
        }
        let blankSources: [String?] = [nil, "", " \t\r\n\u{00A0}"]
        for text in blankSources {
            XCTAssertNil(ReplyMarkdownDocument(message: row(text: text)))
        }
        var queued = row()
        queued.queued = true
        XCTAssertNil(ReplyMarkdownDocument(message: queued))
        queued.queued = nil
        queued.queueId = queued.id
        XCTAssertNil(ReplyMarkdownDocument(message: queued))
    }

    func testOnlyTheSelectedSettledRowIsExportedWhileAnotherReplyStreams() throws {
        let thread = "conversation"
        var state = CompanionState()
        state.apply(.runtime(.init(type: "content.delta", threadId: thread,
                                   delta: "Unfinished stream", streamKind: "assistant_text")))
        XCTAssertEqual(state.streaming[thread], "Unfinished stream")
        XCTAssertTrue(state.visibleTranscript(forThread: thread).isEmpty)

        let selected = row(text: "**Exact saved reply**")
        state.apply(.message(threadId: thread, message: selected))
        var another = row(text: "Different saved reply")
        another.id = "another-reply"
        state.apply(.message(threadId: thread, message: another))
        state.apply(.runtime(.init(type: "content.delta", threadId: thread,
                                   delta: "A new stream", streamKind: "assistant_text")))

        let current = try XCTUnwrap(state.visibleTranscript(forThread: thread).first { $0.id == selected.id })
        let snapshot = try XCTUnwrap(ReplyMarkdownDocument(message: current))
        XCTAssertEqual(snapshot.bytes, Data("**Exact saved reply**".utf8))
        XCTAssertEqual(state.streaming[thread], "A new stream")
    }

    private func row(role: Message.Role = .bot, kind: Message.Kind = .text, text: String? = "Markdown") -> Message {
        Message(id: "reply-1", role: role, kind: kind, at: 1, text: text)
    }
}
