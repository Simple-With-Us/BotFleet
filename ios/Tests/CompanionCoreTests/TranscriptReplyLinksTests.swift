import Foundation
import XCTest
@testable import CompanionCore

final class TranscriptReplyLinksTests: XCTestCase {
    private func row(_ id: String, text: String = "A message", parent: String? = nil, replyTo: String? = nil) -> Message {
        var message = Message(id: id, role: .user, kind: .text, at: 1)
        message.text = text
        message.parentId = parent
        message.replyToId = replyTo
        return message
    }

    private func hostedState(leaf: String?) throws -> CompanionState {
        let json = """
        {"id":"bot","threadId":"thread","name":"Bot","title":"Bot","description":"","notifications":false,
         "color":"gray","unread":false,"modelSelection":{"instanceId":"local","model":"fixture"},"createdAt":0}
        """
        var bot = try JSONDecoder().decode(Bot.self, from: Data(json.utf8))
        bot.activeLeafId = leaf
        var state = CompanionState()
        state.bots = [bot]
        return state
    }

    func testUsesTheExactEarlierVisibleReferenceAndRefreshesWithHistory() {
        let original = row("original", text: "The original answer")
        let twin = row("twin", text: "The original answer")
        let reply = row("reply", text: "Following up", replyTo: original.id)
        let projection = TranscriptReplyLinks(visible: [original, twin, reply], chronological: false)
        XCTAssertEqual(projection.link(for: reply)?.sourceID, original.id)
        XCTAssertEqual(projection.link(for: reply)?.excerpt, "The original answer")
        XCTAssertNil(projection.link(for: row(reply.id, replyTo: twin.id)))
        XCTAssertNil(projection.link(for: row(reply.id, parent: "changed", replyTo: original.id)))

        XCTAssertNil(TranscriptReplyLinks(visible: [twin, reply], chronological: false).link(for: reply))
        XCTAssertNil(TranscriptReplyLinks(visible: [reply, original], chronological: false).link(for: reply))
        let selfReply = row("self", replyTo: "self")
        XCTAssertNil(TranscriptReplyLinks(visible: [selfReply], chronological: false).link(for: selfReply))
        let edited = row(original.id, text: "A revised answer")
        XCTAssertEqual(TranscriptReplyLinks(visible: [edited, reply], chronological: false).link(for: reply)?.excerpt,
                       "A revised answer")
    }

    func testIgnoresQueuedOptimisticAndNonTextRows() {
        let source = row("source")
        let reply = row("reply", replyTo: source.id)
        var queued = source
        queued.queued = true
        var optimistic = source
        optimistic.queueId = source.id
        var tool = source
        tool.kind = .activity
        var command = source
        command.command = MessageCommand(id: "compact", name: "compact", source: "fixture", role: "user")
        var card = source
        card.card = OptionCard(title: "Action", subtitle: "", options: ["Choose"])
        for unavailable in [queued, optimistic, tool, command, card] {
            XCTAssertNil(TranscriptReplyLinks(visible: [unavailable, reply], chronological: false).link(for: reply))
        }

        var pendingReply = reply
        pendingReply.queued = true
        XCTAssertNil(TranscriptReplyLinks(visible: [source, pendingReply], chronological: false).link(for: pendingReply))
        let settled = TranscriptReplyLinks(visible: [source, reply], chronological: false)
        XCTAssertNil(settled.link(for: pendingReply))
        var drained = source
        drained.queueId = "previous-queue-id"
        XCTAssertNotNil(TranscriptReplyLinks(visible: [drained, reply], chronological: false).link(for: reply))
    }

    func testRejectsDuplicateAndCanonicalAliasIDsOnEitherEnd() {
        let source = row("K")
        let alias = row("\u{212A}")
        let reply = row("reply", replyTo: source.id)
        for ambiguous in [[source, source, reply], [source, alias, reply], [alias, reply], [source, reply, reply]] {
            XCTAssertNil(TranscriptReplyLinks(visible: ambiguous, chronological: false).link(for: reply))
        }
        let replyWithExactID = row("\u{212A}", replyTo: "original")
        let links = TranscriptReplyLinks(visible: [row("original"), replyWithExactID], chronological: false)
        XCTAssertNil(links.link(for: row("K", replyTo: "original")))
    }

    func testChronologicalImportsRequireAncestryAndRejectBrokenPaths() {
        let root = row("root")
        let left = row("left", parent: root.id)
        let right = row("right", parent: root.id)
        let crossFork = row("cross-fork", parent: right.id, replyTo: left.id)
        let sameFork = row("same-fork", parent: right.id, replyTo: root.id)
        let links = TranscriptReplyLinks(visible: [root, left, right, crossFork, sameFork], chronological: true)
        XCTAssertNil(links.link(for: crossFork))
        XCTAssertEqual(links.link(for: sameFork)?.sourceID, root.id)

        let unlinked = row("unlinked", replyTo: right.id)
        XCTAssertNil(TranscriptReplyLinks(visible: [root, right, unlinked], chronological: true).link(for: unlinked))
        let malformed = row(right.id, parent: "missing")
        let loop = row(right.id, parent: sameFork.id)
        for badParent in [malformed, loop, row(right.id, parent: ""), row(right.id, parent: right.id)] {
            XCTAssertNil(TranscriptReplyLinks(visible: [root, badParent, sameFork], chronological: true).link(for: sameFork))
        }
        let aliasMiddle = row("\u{212A}", parent: root.id)
        let aliasParent = row(sameFork.id, parent: "K", replyTo: root.id)
        XCTAssertNil(TranscriptReplyLinks(visible: [root, aliasMiddle, aliasParent], chronological: true).link(for: aliasParent))
    }

    func testHostedFactoryConfirmsLeafAndRejectsAnAliasHiddenByTheVisibleBranch() throws {
        let root = row("root")
        let source = row("K", text: "Source on the active path", parent: root.id)
        let fork = row("fork", parent: root.id)
        let reply = row("reply", parent: source.id, replyTo: source.id)
        let visible = [root, source, reply]
        var state = try hostedState(leaf: reply.id)
        state.messages["thread"] = [root, source, fork, reply]
        XCTAssertEqual(state.replyLinks(forThread: "thread", visible: visible).link(for: reply)?.sourceID, source.id)

        state.bots[0].activeLeafId = "arriving-leaf"
        XCTAssertNil(state.replyLinks(forThread: "thread", visible: visible).link(for: reply))
        state.bots[0].activeLeafId = fork.id
        XCTAssertNil(state.replyLinks(forThread: "thread", visible: visible).link(for: reply))
        state.bots[0].activeLeafId = nil
        XCTAssertNil(state.replyLinks(forThread: "thread", visible: visible).link(for: reply))

        state.bots[0].activeLeafId = reply.id
        state.messages["thread"]?.append(row("\u{212A}", parent: fork.id))
        XCTAssertNil(state.replyLinks(forThread: "thread", visible: visible).link(for: reply))
    }

    func testReconnectRequiresTheSameSourceBytesInTheVisibleAndStoredRows() throws {
        let question = row("fixture-checklist-request", text: "Can you update the release checklist?")
        var answer = row("fixture-pinned-reply", text: "Ready", parent: question.id, replyTo: question.id)
        answer.role = .bot
        var state = try hostedState(leaf: answer.id)
        let visible = [question, answer]
        state.messages["thread"] = visible
        let link = try XCTUnwrap(state.replyLinks(forThread: "thread", visible: visible).link(for: answer))
        XCTAssertEqual(link.excerpt, question.text)
        XCTAssertEqual(link.sourceID, question.id)
        state.messages["thread"]?[0].text = "A replacement only the host has seen"
        XCTAssertNil(state.replyLinks(forThread: "thread", visible: visible).link(for: answer))

        var displayed = question
        displayed.text = "Caf\u{E9}"
        state.messages["thread"]?[0].text = "Cafe\u{301}"
        XCTAssertNil(state.replyLinks(forThread: "thread", visible: [displayed, answer]).link(for: answer))
    }

    func testFactoryUsesEarlierRowsForLinearHistoryAndAllowsPagedBranchBoundaries() throws {
        var state = try hostedState(leaf: nil)
        let source = row("source")
        let reply = row("reply", replyTo: source.id)
        state.messages["room"] = [source, reply]
        XCTAssertNotNil(state.replyLinks(forThread: "room", visible: [source, reply]).link(for: reply))
        state.messages["thread"] = [source, reply]
        XCTAssertNotNil(state.replyLinks(forThread: "thread", visible: [source, reply]).link(for: reply))

        let first = row(source.id, parent: "older-page")
        let pagedReply = row(reply.id, parent: source.id, replyTo: source.id)
        let visible = [first, pagedReply]
        state.bots[0].activeLeafId = pagedReply.id
        state.messages["thread"] = visible
        XCTAssertNil(state.replyLinks(forThread: "thread", visible: visible).link(for: pagedReply))
        state.hasMore["thread"] = true
        XCTAssertNotNil(state.replyLinks(forThread: "thread", visible: visible).link(for: pagedReply))
        XCTAssertNil(state.replyLinks(forThread: "thread", visible: [pagedReply]).link(for: pagedReply))
    }

    func testNativeFactoryIgnoresTheHostedLeafAndStillChecksImportedParents() throws {
        var state = try hostedState(leaf: "old-hosted-leaf")
        state.hydrate(Fleet(bots: state.bots, groups: [], usesChronologicalTranscript: true))
        let root = row("root")
        let unrelated = row("unrelated", parent: root.id)
        let valid = row("valid", parent: root.id, replyTo: root.id)
        let sibling = row("sibling", parent: root.id, replyTo: unrelated.id)
        let visible = [root, unrelated, valid, sibling]
        state.messages["thread"] = visible
        let links = state.replyLinks(forThread: "thread", visible: visible)
        XCTAssertEqual(links.link(for: valid)?.sourceID, root.id)
        XCTAssertNil(links.link(for: sibling))
    }

    func testExcerptIsPlainBoundedAndRedactedBeforeItIsShortened() throws {
        let fixtureValue = String(repeating: "v", count: 40)
        let source = row("source", text: """
        ## **Notes**
        <b>First</b> [label](https://example.test/hidden)\u{202E}\tAPI_TOKEN=\(fixtureValue)
        <attached-file path="/fixture/private.pdf" />
        <pasted-text index="1">hidden payload</pasted-text>
        """)
        let reply = row("reply", replyTo: source.id)
        let excerpt = try XCTUnwrap(TranscriptReplyLinks(visible: [source, reply], chronological: false).link(for: reply)?.excerpt)
        XCTAssertTrue(excerpt.hasPrefix("Notes First label API_TOKEN="), excerpt)
        XCTAssertTrue(excerpt.contains("redacted"), excerpt)
        for hidden in [fixtureValue, "private.pdf", "pasted-text", "hidden payload", "example.test", "<b>", "\u{202E}"] {
            XCTAssertFalse(excerpt.contains(hidden), excerpt)
        }
        let styledKey = row(source.id, text: "**API_TOKEN**=\(fixtureValue)")
        let styled = try XCTUnwrap(TranscriptReplyLinks(visible: [styledKey, reply], chronological: false).link(for: reply)?.excerpt)
        XCTAssertTrue(styled.contains("redacted"))
        XCTAssertFalse(styled.contains(fixtureValue))

        let family = "👩‍👩‍👧‍👦"
        let unicodeSource = row(source.id, text: String(repeating: family, count: 120))
        let short = try XCTUnwrap(TranscriptReplyLinks(visible: [unicodeSource, reply], chronological: false).link(for: reply)?.excerpt)
        XCTAssertLessThanOrEqual(short.count, 96)
        XCTAssertLessThanOrEqual(short.utf8.count, 384)
        XCTAssertTrue(short.hasSuffix("…"))
        XCTAssertTrue(short.dropLast().allSatisfy { String($0) == family })
    }

    func testAttachmentOnlyAndSuppressedPayloads() {
        let reply = row("reply", replyTo: "source")
        let attachment = row("source", text: #"<attached-file path="/fixture/private.pdf" />"#)
        XCTAssertEqual(TranscriptReplyLinks(visible: [attachment, reply], chronological: false).link(for: reply)?.excerpt,
                       "Attachment")
        var audio = row("source", text: "")
        audio.recording = IncomingRecording(path: "/fixture/private.wav", transcript: "Undisplayed recording transcript")
        XCTAssertEqual(TranscriptReplyLinks(visible: [audio, reply], chronological: false).link(for: reply)?.excerpt, "Recording")
        let large = row("source", text: String(repeating: "x", count: 40_000))
        XCTAssertEqual(TranscriptReplyLinks(visible: [large, reply], chronological: false).link(for: reply)?.excerpt,
                       "Long Message")
        for payload in [" \n\t ", "<attached-file path=unterminated", "<script>raw payload</script>",
                        #"{"event":"raw payload"}"#, "data:text/plain;base64,ZWxpc2lvbg==",
                        "[UNTRUSTED WEBHOOK EVENT DATA]\nraw payload"] {
            XCTAssertNil(TranscriptReplyLinks(visible: [row("source", text: payload), reply], chronological: false).link(for: reply))
        }
    }

    func testLongImportedHistoryUsesOneAncestryProjection() {
        let root = row("root")
        let history = [root] + (1...3_000).map { offset in
            row("row-\(offset)", parent: offset == 1 ? root.id : "row-\(offset - 1)", replyTo: root.id)
        }
        let links = TranscriptReplyLinks(visible: history, chronological: true)
        XCTAssertTrue(history.dropFirst().allSatisfy { links.link(for: $0)?.sourceID == root.id })
    }
}
