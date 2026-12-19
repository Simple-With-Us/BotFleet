import Foundation
import Testing
@testable import CompanionCore

struct MacComposerCommandsTests {
    private func submission(
        _ text: String = "/new",
        host: MacComposerHost = .nativeThisMac,
        destination: MacComposerDestination = .bot("bot"),
        attachments: [PendingChatAttachment] = []
    ) -> (MacComposerDrafts, MacComposerTarget, MacComposerSubmission) {
        let target = MacComposerTarget(
            generation: UUID(),
            address: MacComposerDraftAddress(host: host, destination: destination, threadId: "conversation")
        )
        var drafts = MacComposerDrafts()
        drafts.update(target, whileCurrent: target) {
            $0.text = text
            $0.attachments = attachments
        }
        return (drafts, target, drafts.submission(to: target))
    }

    private func file(_ name: String) -> PendingChatAttachment {
        PendingChatAttachment(name: name, mime: "text/plain", data: Data(name.utf8))
    }

    @Test func newConversationCommandClassifiesComposerState() {
        let (_, _, ready) = submission("  /NeW  ")
        #expect(MacNewConversationCommand.evaluate(ready, isAvailable: true, isBusy: false, hasMessages: true) == .ready)

        let (_, _, withAttachment) = submission(attachments: [file("notes.txt")])
        #expect(MacNewConversationCommand.evaluate(withAttachment, isAvailable: true, isBusy: false, hasMessages: true) == .attachments)
        #expect(MacNewConversationCommand.evaluate(ready, isAvailable: false, isBusy: false, hasMessages: true) == .unavailable)
        #expect(MacNewConversationCommand.evaluate(ready, isAvailable: true, isBusy: true, hasMessages: true) == .busy)
        #expect(MacNewConversationCommand.evaluate(ready, isAvailable: true, isBusy: false, hasMessages: false) == .empty)
    }

    @Test func newConversationWaitsForAPendingDropBeforeCheckingHistory() throws {
        let (original, target, ready) = submission()
        var drafts = original
        let visit = UUID()
        let begunTicket = drafts.beginImport(to: target, whileCurrent: target)
        let ticket = try #require(begunTicket)
        let importing = drafts.submission(to: target)

        #expect(importing.attachments.isEmpty)
        #expect(!importing.matchesDraft(of: ready))
        #expect(MacNewConversationCommand.evaluate(importing, isAvailable: true, isBusy: false, hasMessages: true) == .importing)
        #expect(!MacNewConversationCommand.importing.canSubmit)
        #expect(MacNewConversationCommand.Check(submission: importing, navigation: visit) == nil)

        drafts.finishImport(ticket)
        let emptyDrop = drafts.submission(to: target)
        #expect(MacNewConversationCommand.Check(submission: emptyDrop, navigation: visit) != nil)
        #expect(MacNewConversationCommand.evaluate(emptyDrop, isAvailable: true, isBusy: false, hasMessages: true) == .ready)

        let begunFileDrop = drafts.beginImport(to: target, whileCurrent: target)
        let fileDrop = try #require(begunFileDrop)
        drafts.update(target, whileCurrent: target) { $0.attachments = [file("notes.txt")] }
        drafts.finishImport(fileDrop)
        let attached = drafts.submission(to: target)
        #expect(MacNewConversationCommand.evaluate(attached, isAvailable: true, isBusy: false, hasMessages: true) == .attachments)
        #expect(MacNewConversationCommand.Check(submission: attached, navigation: visit) == nil)
    }

    @Test func newConversationCommandMatchesOnlyTheExactNativeBotCommand() {
        for text in ["/new please", "/newthing", "say /new", "'/new'", "/new\nmore", "", " /new /new"] {
            let (_, _, candidate) = submission(text)
            #expect(MacNewConversationCommand.evaluate(candidate, isAvailable: true, isBusy: false, hasMessages: true) == nil)
        }
        let (_, _, room) = submission(destination: .room("bot"))
        let (_, _, legacyLocal) = submission(host: .thisMac(origin: HostRecord.thisMac.origin.url))
        let (_, _, remote) = submission(host: .server(
            recordID: "saved-server", hostID: "server:fixture", origin: URL(string: "https://fleet.example")!
        ))
        for candidate in [room, legacyLocal, remote] {
            #expect(MacNewConversationCommand.evaluate(candidate, isAvailable: true, isBusy: false, hasMessages: true) == nil)
        }
    }

    @Test func delayedCommandChecksCannotCrossVisitsOrReplacedDrafts() throws {
        let (original, target, submission) = self.submission()
        let visit = UUID()
        var drafts = original
        func check(_ navigation: UUID) -> MacNewConversationCommand.Check? {
            .init(submission: drafts.submission(to: target), navigation: navigation)
        }
        let first = try #require(check(visit))
        #expect(MacNewConversationCommand.evaluate(submission, isAvailable: true, isBusy: false, hasMessages: nil) == .checking)
        #expect(first == check(visit))
        #expect(first != check(UUID()))
        drafts.update(target, whileCurrent: target) { $0.text = "replacement" }
        #expect(check(visit) == nil)
        drafts.update(target, whileCurrent: target) { $0.text = "/new" }
        #expect(first != check(visit))
    }

    @Test func historyFailureDistinguishesOwnershipFromRetryableReads() {
        let missing = NativeDesktopChatError.threadNotOwned(threadId: "other")
        let archived = NativeDesktopChatError.threadArchived(threadId: "old")
        #expect(MacNewConversationCommand.historyFailure(missing) == .unavailable)
        #expect(MacNewConversationCommand.historyFailure(archived) == .unavailable)
        #expect(MacNewConversationCommand.historyFailure(CancellationError()) == .readFailed)
        #expect(MacNewConversationCommand.historyFailure(URLError(.cannotOpenFile)) == .readFailed)
        #expect(!MacNewConversationCommand.readFailed.canSubmit)
    }

    @Test func repeatedReturnCannotEditTheReservedCommand() {
        let send = ComposerReturnKey.sendsMessage
        #expect(send.action(shiftHeld: false, canSend: true, newConversation: true) == .submit)
        #expect(send.action(shiftHeld: false, canSend: false, newConversation: true) == .consume)
        #expect(send.action(shiftHeld: true, canSend: false, newConversation: true) == .passToEditor)
        #expect(send.action(shiftHeld: false, canSend: false, newConversation: false) == .passToEditor)
        let newline = ComposerReturnKey.insertsNewLine
        #expect(newline.action(shiftHeld: false, canSend: false, newConversation: true) == .passToEditor)
    }

    @Test func pendingReturnReservesTheExactDraftWhileChecking() {
        let (original, target, request) = submission()
        var drafts = original
        #expect(MacNewConversationCommand.checking.canSubmit)
        #expect(MacNewConversationCommand.ready.canSubmit)
        for refusal in [MacNewConversationCommand.unavailable, .busy, .empty, .attachments] {
            #expect(!refusal.canSubmit)
        }
        let reserved = drafts.beginSend(request, whileCurrent: target)
        let duplicate = drafts.beginSend(request, whileCurrent: target)
        #expect(reserved)
        #expect(!duplicate)
        drafts.update(target, whileCurrent: target) { $0.text = "replacement" }
        #expect(!drafts.isCurrent(request, whileCurrent: target))
        drafts.finishSend(request)
        #expect(!drafts.hasSendInFlight(to: target))
        #expect(drafts[target].text == "replacement")
    }

    @Test func newCommandRequiresTheCapturedDraftToRemainCurrent() {
        let (original, target, candidate) = submission()
        var drafts = original
        #expect(drafts.isCurrent(candidate, whileCurrent: target))
        drafts.update(target, whileCurrent: target) { $0.text = "replacement" }
        drafts.update(target, whileCurrent: target) { $0.text = "/new" }
        #expect(!drafts.isCurrent(candidate, whileCurrent: target))
        drafts.didSend(candidate, includeAttachments: false)
        #expect(drafts[target].text == "/new")
    }

    @Test func sendingNewCommandWithoutAttachmentsPreservesAChangedDraft() {
        let (original, target, candidate) = submission()
        var drafts = original
        let first = drafts.beginSend(candidate, whileCurrent: target)
        let duplicate = drafts.beginSend(candidate, whileCurrent: target)
        #expect(first)
        #expect(!duplicate)
        drafts.update(target, whileCurrent: target) {
            $0.text = "newer edit"
            $0.attachments = [file("keep.txt")]
        }
        drafts.didSend(candidate, includeAttachments: false)
        #expect(drafts[target].text == "newer edit")
        #expect(drafts[target].attachments.map(\.name) == ["keep.txt"])
    }

    @Test func onlyOffersSupportedActions() {
        let review = MacComposerCommand.available(canCreate: false, canFind: false, canAsk: false, canReview: true)
        #expect(review == [.reviewSkills])
        #expect(review.first?.matches("/REF") == true)
        #expect(review.first?.alias == "/refine")
        #expect(MacComposerCommand.available(canCreate: true, canFind: true, canAsk: false) == [.newConversation, .find])
        #expect(MacComposerCommand.available(canCreate: false, canFind: true, canAsk: true) == [.find, .sideQuestion])
        #expect(MacComposerCommand.available(canCreate: false, canFind: true, canAsk: false) == [.find])
        #expect(MacComposerCommand.available(canCreate: false, canFind: false, canAsk: false).isEmpty)
    }

    @Test func searchIsSeparateFromOrdinaryDraftsAndSideQuestionArgs() {
        for draft in ["Review /new tomorrow", "/btw why is that?", "/tmp/file", "/新", "/find\nmore", " /find"] {
            #expect(MacComposerCommand.searchSeed(from: draft).isEmpty)
        }
        #expect(MacComposerCommand.searchSeed(from: "/") == "/")
        #expect(MacComposerCommand.searchSeed(from: "/BT") == "/BT")
        #expect(MacComposerCommand.sideQuestion.matches("/BT"))
        #expect(MacComposerCommand.sideQuestion.matches("Side Question"))
        #expect(!MacComposerCommand.newConversation.matches("/BT"))
        #expect(!MacComposerCommand.find.matches("/find in"))
    }

    @Test func aReconnectedHostRetainedThreadOrRoomCannotReuseTheCapturedScope() {
        let generation = UUID()
        let original = MacComposerCommandScope(generation: generation, destination: .bot, ownerID: "a", threadID: "one")
        #expect(original == MacComposerCommandScope(generation: generation, destination: .bot, ownerID: "a", threadID: "one"))
        #expect(original != MacComposerCommandScope(generation: UUID(), destination: .bot, ownerID: "a", threadID: "one"))
        #expect(original != MacComposerCommandScope(generation: generation, destination: .bot, ownerID: "a", threadID: "two"))
        #expect(original != MacComposerCommandScope(generation: generation, destination: .bot, ownerID: "b", threadID: "one"))
        #expect(original != MacComposerCommandScope(generation: generation, destination: .room, ownerID: "a", threadID: "one"))
        #expect(MacComposerCommandScope(generation: generation, destination: .bot, ownerID: "a", threadID: "café") !=
            MacComposerCommandScope(generation: generation, destination: .bot, ownerID: "a", threadID: "cafe\u{301}"))
    }

    @Test func skillsComeFromTheEnabledIndexAndOnlyUseValidNameSegments() throws {
        let response = try JSONDecoder().decode(SkillsResponse.self, from: Data(#"""
        {
            "skills": [
                {"name":"write-notes","enabled":true},
                {"name":"read-notes","enabled":true},
                {"name":"read-notes","enabled":true},
                {"name":"disabled","enabled":false},
                {"name":"over-budget","enabled":true},
                {"name":"../config","enabled":true},
                {"name":"double--hyphen","enabled":true}
            ],
            "notIndexed": ["over-budget"]
        }
        """#.utf8))
        #expect(MacComposerCommand.indexedSkills(response).map(\.name) == ["read-notes", "write-notes"])
    }
}
