#if os(macOS)
import Foundation
import XCTest
@testable import CompanionCore

final class MacConversationSkillReviewTests: XCTestCase {
    func testOnlyTheExactBareCommandOpensTheReview() {
        XCTAssertEqual(MacConversationSkillReview.command(in: " \t/ReFiNe  \n "), .review)
        XCTAssertEqual(MacConversationSkillReview.command(in: "/refine\nnext"), .hasArguments)
        XCTAssertEqual(MacConversationSkillReview.command(in: "/refine more"), .hasArguments)
        for text in ["/refined", "/refine?", "try /refine", "/btw why?", ""] {
            XCTAssertNil(MacConversationSkillReview.command(in: text))
        }
    }

    func testLocalReviewOnlyOffersBoundedSavedUserPrompts() throws {
        let messages = try [
            row("older", text: "An older prompt"),
            row("first", text: "Check changes before publishing"),
            row("tool", role: "bot", kind: "activity", text: "A private tool trace"),
            row("bot", role: "bot", text: "A bot response"),
            row("system", role: "system", text: "An automated instruction"),
            row("queued", text: "Waiting to send", queued: true),
            row("waiting-id", text: "Also waiting", queueId: "waiting-id"),
            row("comment", text: "<file-comments>Read private attachment</file-comments>"),
            row("secret", text: "Authorization: Bearer synthetic-test-value-1234567"),
            row("only-image", text: #"<attached-image path="/private/example.png" />"#),
            row("second", text: #"Verify checks <attached-file path="/private/example.txt" />"#),
            row("command", text: "/refine"),
            row("third", text: String(repeating: "🧑🏽‍💻", count: 100)),
        ]

        let prompts = MacConversationSkillReview.recentPrompts(in: messages)
        XCTAssertEqual(prompts.map(\.id), ["first", "second", "third"].map { Data($0.utf8) })
        XCTAssertEqual(prompts[1].text, "Verify checks")
        XCTAssertLessThanOrEqual(prompts[2].text.utf8.count, 400)
        XCTAssertTrue(prompts[2].text.hasSuffix("…"))
        XCTAssertTrue(prompts[2].text.dropLast().allSatisfy { $0 == "🧑🏽‍💻" })
    }

    func testLocalDraftNeedsAnExplicitSelectionAndOnlyIncludesSelectedExamples() throws {
        let rows = try [
            row("first", text: "Check the selected change"),
            row("second", text: "Keep private context out of the notes"),
        ]
        let prompts = MacConversationSkillReview.recentPrompts(in: rows)
        XCTAssertNil(MacConversationSkillReview.localDraft(from: prompts, selecting: []))
        XCTAssertNil(MacConversationSkillReview.localDraft(from: prompts, selecting: [Data("missing".utf8)]))
        let draft = try XCTUnwrap(MacConversationSkillReview.localDraft(from: prompts, selecting: [prompts[1].id]))
        XCTAssertTrue(draft.contains("Steps And Checks"))
        XCTAssertTrue(draft.contains("Keep private context out of the notes"))
        XCTAssertFalse(draft.contains("Check the selected change"))
    }

    func testPairedPromptsAreFullPlainTextFromTheLastTenTextRows() throws {
        let boundary = String(repeating: "é", count: 200)
        let messages = try [
            row("outside-window", text: "Older prompt"),
            row("exact-limit", text: boundary),
            row("surrounding-space", text: " Do not trim this"),
            row("bom", text: "\u{FEFF}Hidden leading whitespace"),
            row("too-long", text: boundary + "x"),
            row("attachment", text: "Review <ATTACHED-file path=\"fixture.txt\" />"),
            row("marker", text: "<file-comments>Read this</file-comments>"),
            row("secret", text: "Authorization: Bearer synthetic-test-value-1234567"),
            row("eligible", text: "Check revisions\nThen compare the diff"),
            row("bot-first", role: "bot", text: "First reply"),
            row("bot-second", role: "bot", text: "Second reply"),
            row("system", role: "system", text: "Do not count system rows"),
            row("activity", role: "bot", kind: "activity", text: "Do not count activities"),
            row("pending", text: "Do not count queued rows", queueId: "pending"),
            row("blank", text: "\u{FEFF}  \n"),
        ]
        let prompts = MacConversationSkillReview.pairedPrompts(in: messages)
        XCTAssertEqual(prompts.map(\.id), [Data("exact-limit".utf8), Data("eligible".utf8)])
        XCTAssertEqual(prompts.map(\.text), [boundary, "Check revisions\nThen compare the diff"])
    }

    func testPairedSelectionMustStillHaveTheExactReviewedBytes() throws {
        let original = try row("selected", text: "Cafe\u{301}")
        let edited = try row("selected", text: "Café")
        let target = MacComposerTarget(generation: UUID(), address: .init(
            host: .thisMac(origin: HostRecord.thisMac.origin.url), destination: .bot("bot"), threadId: "thread"
        ))
        let shown = MacConversationSkillReview.pairedPrompts(in: [original])
        let review = MacConversationSkillReview(target: target, source: .paired(shown))
        let selected = Set([Data("selected".utf8)])
        XCTAssertNil(review.selectedPairedPrompts([], in: [original]))
        XCTAssertNil(review.selectedPairedPrompts(selected.union([Data("different".utf8)]), in: [original]))
        XCTAssertEqual(review.selectedPairedPrompts(selected, in: [original]), shown)
        XCTAssertNil(review.selectedPairedPrompts(selected, in: [edited]))
    }

    func testAReviewIgnoresSiblingPromptsAndInvalidatesAfterAnActiveBranchSwitch() throws {
        let resource = try XCTUnwrap(
            Bundle.module.url(forResource: "bots-paged", withExtension: "json", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "bots-paged", withExtension: "json")
        )
        var bot = try XCTUnwrap(JSONDecoder().decode(Fleet.self, from: Data(contentsOf: resource)).bots.first)
        let original = try row("original", text: "Only the original prompt")
        let sibling = try row("sibling", text: "Only the other prompt")
        let firstLeaf = try row("first-leaf", role: "bot", text: "Original answer", parentId: original.id)
        let secondLeaf = try row("second-leaf", role: "bot", text: "Other answer", parentId: sibling.id)
        bot.threadId = "thread"
        bot.messages = [original, firstLeaf, sibling, secondLeaf]
        bot.activeLeafId = firstLeaf.id
        let target = MacComposerTarget(generation: UUID(), address: .init(
            host: .thisMac(origin: HostRecord.thisMac.origin.url), destination: .bot(bot.id), threadId: bot.threadId
        ))
        var state = CompanionState()
        state.hydrate(Fleet(bots: [bot], groups: []))
        let first = MacConversationSkillReview.transcript(for: target, in: state)
        XCTAssertEqual(first.map(\.id), [original.id, firstLeaf.id])
        let review = MacConversationSkillReview(target: target, source: .paired(MacConversationSkillReview.pairedPrompts(in: first)),
                                                activeLeafID: MacConversationSkillReview.activeLeaf(for: target, in: state))
        XCTAssertTrue(review.isCurrent(target: target, presentedID: review.id, activeLeafID: firstLeaf.id))
        state.apply(.thread(threadId: bot.threadId, activeLeafId: secondLeaf.id))
        let second = MacConversationSkillReview.transcript(for: target, in: state)
        XCTAssertEqual(second.map(\.id), [sibling.id, secondLeaf.id])
        XCTAssertFalse(review.isCurrent(
            target: target, presentedID: review.id, activeLeafID: MacConversationSkillReview.activeLeaf(for: target, in: state)
        ))
        XCTAssertNil(review.selectedPairedPrompts([Data(original.id.utf8)], in: second))
    }

    func testCurrentReviewRequiresItsOriginalHostOwnerThreadGenerationAndPresentation() throws {
        let generation = UUID()
        let server = MacComposerHost.server(
            recordID: "saved-server", hostID: "paired-host", origin: try XCTUnwrap(URL(string: "https://server.example.test"))
        )
        func target(host: MacComposerHost = .nativeThisMac, bot: String = "bot", thread: String = "thread") -> MacComposerTarget {
            MacComposerTarget(generation: generation, address: .init(host: host, destination: .bot(bot), threadId: thread))
        }
        let original = target()
        let review = MacConversationSkillReview(target: original, source: .local([]))
        XCTAssertTrue(review.isCurrent(target: original, presentedID: review.id))
        XCTAssertFalse(review.isCurrent(target: target(host: server), presentedID: review.id))
        XCTAssertFalse(review.isCurrent(target: target(bot: "another-bot"), presentedID: review.id))
        XCTAssertFalse(review.isCurrent(target: target(thread: "another-thread"), presentedID: review.id))
        let reconnected = MacComposerTarget(generation: UUID(), address: original.address)
        XCTAssertFalse(review.isCurrent(target: reconnected, presentedID: review.id))
        XCTAssertFalse(review.isCurrent(target: original, presentedID: nil))
        XCTAssertFalse(review.isCurrent(target: original, presentedID: UUID()))
    }

    func testPairedReviewRecognizesAnInsufficientAnswerAndScrubsCopyText() throws {
        XCTAssertEqual(MacConversationSkillReview.pairedSuggestion(in: " NO_REUSABLE_SKILL\n"), .insufficientContext)
        XCTAssertEqual(MacConversationSkillReview.pairedSuggestion(in: ""), .unavailable)
        XCTAssertEqual(MacConversationSkillReview.pairedSuggestion(in: String(repeating: "a", count: 20_001)), .unavailable)
        let answer = "Check access\nAuthorization: Bearer synthetic-test-value-1234567"
        let safe = try XCTUnwrap(MacConversationSkillReview.sanitizedSuggestion(answer))
        XCTAssertTrue(safe.contains("Check access"))
        XCTAssertFalse(safe.contains("synthetic-test-value"))
        XCTAssertEqual(MacConversationSkillReview.pairedSuggestion(in: answer), .draft(safe))
    }

    private func row(
        _ id: String,
        role: String = "user",
        kind: String = "text",
        text: String,
        queued: Bool = false,
        queueId: String? = nil,
        parentId: String? = nil
    ) throws -> Message {
        var object: [String: Any] = ["id": id, "role": role, "kind": kind, "at": 1, "text": text, "queued": queued]
        object["queueId"] = queueId
        object["parentId"] = parentId
        return try JSONDecoder().decode(Message.self, from: JSONSerialization.data(withJSONObject: object))
    }
}
#endif
