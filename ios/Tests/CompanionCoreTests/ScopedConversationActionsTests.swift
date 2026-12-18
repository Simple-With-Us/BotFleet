import Foundation
import XCTest
@testable import CompanionCore

final class ScopedConversationActionsTests: XCTestCase {
    func testOlderPartialFeedbackStaysReadableAndCannotBecomeAPlainEdit() throws {
        let data = Data(#"""
        {"role":"user","id":"previous","kind":"text","at":1,"text":"Review the selection",
         "fileComments":[{"selectedText":"private annotation"}]}
        """#.utf8)
        let message = try JSONDecoder().decode(Message.self, from: data)
        XCTAssertEqual(message.fileComments?.first?.selectedText, "private annotation")
        XCTAssertTrue(ScopedConversationActions.hasAttachmentPayload(message))
        let branch = try XCTUnwrap(ScopedConversationActions.Branch(visible: [message], expectedLeafID: message.id))
        XCTAssertNil(branch.edit(message.id))
        let decoded = try JSONDecoder().decode(Message.self, from: JSONEncoder().encode(message))
        XCTAssertEqual(decoded.fileComments, message.fileComments)
    }

    private func user(_ id: String, _ text: String = "Do the work", parent: String? = nil) -> Message {
        var row = Message(id: id, role: .user, kind: .text, at: 1)
        row.text = text
        row.parentId = parent
        return row
    }

    private func reply(_ id: String, parent: String) -> Message {
        var row = Message(id: id, role: .bot, kind: .text, at: 2)
        row.text = "Done"
        row.parentId = parent
        return row
    }

    private func failure(_ id: String, parent: String) -> Message {
        var row = Message(id: id, role: .bot, kind: .activity, at: 2)
        row.tool = ToolActivity(name: "error: Engine stopped")
        row.parentId = parent
        return row
    }

    func testMissingLeafOrAncestryMismatchBlocksActions() {
        let prompt = user("prompt")
        let answer = reply("answer", parent: prompt.id)
        XCTAssertNil(ScopedConversationActions.Branch(visible: [prompt], expectedLeafID: answer.id))
        XCTAssertNil(ScopedConversationActions.Branch(visible: [user("sibling"), answer], expectedLeafID: answer.id))
        XCTAssertNil(ScopedConversationActions.Branch(visible: [prompt, prompt, answer], expectedLeafID: answer.id))
    }

    func testRetryBindsTheExactTerminalErrorAndItsNearestPrompt() throws {
        let first = user("first")
        let answer = reply("answer", parent: first.id)
        let prompt = user("prompt", parent: answer.id)
        let error = failure("error", parent: prompt.id)
        let newer = user("new-prompt", parent: error.id)
        let rows = [first, answer, prompt, error]
        let branch = try XCTUnwrap(ScopedConversationActions.Branch(visible: rows, expectedLeafID: error.id))
        let retry = try XCTUnwrap(branch.retry)
        XCTAssertEqual(retry.kind, .retry)
        XCTAssertEqual(retry.sourceID, prompt.id)
        XCTAssertEqual(retry.anchorID, error.id)
        XCTAssertNil(branch.regenerate)

        let changed = try XCTUnwrap(ScopedConversationActions.Branch(visible: rows + [newer], expectedLeafID: newer.id))
        XCTAssertFalse(changed.contains(retry))

        let afterReply = failure("stale-error", parent: answer.id)
        let failedActivity = try XCTUnwrap(
            ScopedConversationActions.Branch(visible: [first, answer, afterReply], expectedLeafID: afterReply.id)
        )
        XCTAssertNil(failedActivity.retry)
        XCTAssertNil(failedActivity.regenerate)
    }

    func testRegenerateFollowsLatestReplyAndRejectsAnInvalidNearestStarter() throws {
        let earlier = user("earlier")
        let oldReply = reply("old-reply", parent: earlier.id)
        let prompt = user("prompt", parent: oldReply.id)
        let answer = reply("answer", parent: prompt.id)
        let branch = try XCTUnwrap(
            ScopedConversationActions.Branch(visible: [earlier, oldReply, prompt, answer], expectedLeafID: answer.id)
        )
        let rerun = try XCTUnwrap(branch.regenerate)
        XCTAssertEqual(rerun.kind, .regenerate)
        XCTAssertEqual(rerun.sourceID, prompt.id)
        XCTAssertEqual(rerun.anchorID, answer.id)

        var attachment = prompt
        attachment.text = "Review this\n<attached-file path=\"/fixture/example.pdf\" />"
        let blocked = try XCTUnwrap(
            ScopedConversationActions.Branch(visible: [earlier, oldReply, attachment, answer], expectedLeafID: answer.id)
        )
        XCTAssertNil(blocked.regenerate)
        XCTAssertNil(blocked.edit(attachment.id))
        XCTAssertNotNil(blocked.edit(earlier.id))
    }

    func testDrainedBatchDoesNotOfferEditingOrRerunningItsLastRow() throws {
        var first = user("first", "Review this\n<attached-file path=\"/fixture/example.pdf\" />")
        first.queueId = "queue-first"
        var last = user("last", "Then consider this", parent: first.id)
        last.queueId = "queue-last"
        let answer = reply("answer", parent: last.id)
        let error = failure("error", parent: last.id)
        let completed = try XCTUnwrap(ScopedConversationActions.Branch(
            visible: [first, last, answer], expectedLeafID: answer.id
        ))
        let failed = try XCTUnwrap(ScopedConversationActions.Branch(
            visible: [first, last, error], expectedLeafID: error.id
        ))
        XCTAssertNil(completed.edit(last.id))
        XCTAssertNil(completed.regenerate)
        XCTAssertNil(failed.retry)
    }

    func testAttachmentsAndStructuredFileFeedbackAreNeverEditableOrRetried() throws {
        let feedback = try JSONDecoder().decode(Message.self, from: Data("""
        {
          "role":"user","id":"feedback","kind":"text","at":1,"text":"Feedback on fixture",
          "fileComments":[{"kind":"file","path":"/fixture/file.csv","name":"file.csv",
                           "anchor":{"kind":"cells","start":"A1","end":"A3"},
                           "quote":"fixture","note":"Update the values"}]
        }
        """.utf8))
        let error = failure("error", parent: feedback.id)
        let branch = try XCTUnwrap(
            ScopedConversationActions.Branch(visible: [feedback, error], expectedLeafID: error.id)
        )
        XCTAssertTrue(ScopedConversationActions.hasAttachmentPayload(feedback))
        XCTAssertNil(branch.edit(feedback.id))
        XCTAssertNil(branch.retry)

        XCTAssertNil(ScopedConversationActions.editedText("Added <ATTACHED_FILE path=\"fixture\" />"))
        XCTAssertNil(ScopedConversationActions.editedText("Added /api/attachments/fixture.pdf"))
        XCTAssertNil(ScopedConversationActions.editedText("Added <file_comments>"))
        XCTAssertNil(ScopedConversationActions.editedText("Added <pasted-text index=\"1\">content</pasted-text>"))
        XCTAssertNil(ScopedConversationActions.editedText("Added \0"))
        XCTAssertNil(ScopedConversationActions.editedText(String(repeating: "🙂", count: 16_385)))
        XCTAssertEqual(ScopedConversationActions.editedText("  keep my line\nand Unicode 🙂 "), "keep my line\nand Unicode 🙂")
    }

    func testAQuotedPromptRequiresTheOriginalAncestorAndSiblingVersionCanHaveFiles() throws {
        let root = user("original")
        let answer = reply("answer", parent: root.id)
        var prompt = user("prompt", parent: answer.id)
        prompt.replyToId = root.id
        let complete = try XCTUnwrap(
            ScopedConversationActions.Branch(visible: [root, answer, prompt], expectedLeafID: prompt.id)
        )
        let partial = try XCTUnwrap(
            ScopedConversationActions.Branch(visible: [answer, prompt], expectedLeafID: prompt.id)
        )
        XCTAssertNotNil(complete.edit(prompt.id))
        XCTAssertNil(partial.edit(prompt.id))
        XCTAssertTrue(complete.canSwitchVersion(
            from: prompt.id, to: user("other-version", "<attached-image path=\"/fixture.png\" />", parent: answer.id)
        ))
        XCTAssertFalse(complete.canSwitchVersion(from: prompt.id, to: user("unrelated", parent: root.id)))
        XCTAssertFalse(complete.canSwitchVersion(from: prompt.id, to: prompt))
    }

    func testWireBodiesNeverContainAnUnscopedWriteAndReceiptMustMatch() throws {
        let requestID = "9a7ce8c4-6220-4731-9c2a-138a9cf68344"
        let rerun = ScopedConversationActions.RerunBody(scope: .init(
            threadId: "thread", expectedActiveLeafId: "leaf", requestId: requestID,
            action: .retry, anchorMessageId: "failure", text: nil
        ))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(rerun)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["scope"])
        let scope = try XCTUnwrap(object["scope"] as? [String: String])
        XCTAssertEqual(scope, [
            "threadId": "thread", "expectedActiveLeafId": "leaf", "requestId": requestID,
            "action": "retry", "anchorMessageId": "failure"
        ])

        let version = ScopedConversationActions.VersionBody(scope: .init(
            threadId: "thread", expectedActiveLeafId: "leaf", requestId: requestID, messageId: "sibling"
        ))
        let versionObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(version)) as? [String: Any]
        )
        XCTAssertEqual(Set(versionObject.keys), ["scope"])
        XCTAssertEqual((versionObject["scope"] as? [String: String])?["messageId"], "sibling")

        let confirmed = ScopedConversationActions.Receipt(ok: true, threadId: "thread", messageId: "fork", activeLeafId: "fork")
        XCTAssertEqual(confirmed.confirmedLeaf(for: "thread", previousLeaf: "leaf", startsTurn: true), "fork")
        XCTAssertNil(confirmed.confirmedLeaf(for: "other-thread", previousLeaf: "leaf", startsTurn: true))
        XCTAssertNil(confirmed.confirmedLeaf(for: "thread", previousLeaf: "fork", startsTurn: true))
        let wrongFork = ScopedConversationActions.Receipt(ok: true, threadId: "thread", messageId: "different", activeLeafId: "fork")
        XCTAssertNil(wrongFork.confirmedLeaf(for: "thread", previousLeaf: "leaf", startsTurn: true))
        XCTAssertThrowsError(try JSONDecoder().decode(
            ScopedConversationActions.Receipt.self, from: Data(#"{"ok":true}"#.utf8)
        ))
    }
}
