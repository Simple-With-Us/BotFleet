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

    func testReplacesStandaloneFileAndImagePathsWhilePreservingEveryOtherByte() throws {
        let text = "  ## Cafe\u{301} 🧪\r\n\r\n"
            + "<attached-file path=\"/private/example/attachments/first.pdf\" />  \r\n"
            + "<attached-image path=\"C:\\private\\attachments\\screenshot.png\"/>\t\r\n"
            + "<attached-file path=\"/api/attachments/日本語.pdf\" >\r\n\r\n"
            + "A [link](https://example.test/guide).  \r\n\r\n"
        let expected = "  ## Cafe\u{301} 🧪\r\n\r\n"
            + "first.pdf  \r\nscreenshot.png\t\r\n日本語.pdf\r\n\r\n"
            + "A [link](https://example.test/guide).  \r\n\r\n"
        let document = try XCTUnwrap(ReplyMarkdownDocument(message: row(text: text)))
        XCTAssertEqual(document.bytes, Data(expected.utf8))
    }

    func testKeepsLiteralMarkerExamplesInFencesIndentationProseAndComments() throws {
        let sample = "<attached-file path=\"/fixture/attachments/example.pdf\" />"
        let examples = "   ````markdown\r\n```\r\n\r\n\(sample)\r\n\r\n````\r\n\r\n"
            + "~~~xml\n\(sample)\n~~~\n\n"
            + "    \(sample)\n\n"
            + "The literal `\(sample)` is an example.\n\n"
            + "Ordinary prose\n\(sample)\n\n"
            + "\(sample)\nMore prose in the same block.\n\n"
            + "<!-- example\n\n\(sample)\n\n-->\n\n"
            + "<pre>\n\n\(sample)\n\n</pre>\n\n"
        let document = try XCTUnwrap(ReplyMarkdownDocument(message: row(text: examples + sample)))
        XCTAssertEqual(document.bytes, Data((examples + "example.pdf").utf8))
    }

    func testEscapedFilenamesAreRenderedAsTextRatherThanHiddenPathsOrMarkup() throws {
        let text = "<attached-file path=\"/private/attachments/Cafe\u{301} 👩‍💻 &amp; [draft]&#10;copy.md\" />"
        let document = try XCTUnwrap(ReplyMarkdownDocument(message: row(text: text)))
        XCTAssertEqual(document.bytes, Data("Cafe\u{301} 👩‍💻 \\& \\[draft\\] copy.md".utf8))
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
