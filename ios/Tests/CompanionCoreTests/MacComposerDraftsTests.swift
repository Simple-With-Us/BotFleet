import Foundation
import XCTest
@testable import CompanionCore

final class MacComposerDraftsTests: XCTestCase {
    private let local = MacComposerHost.thisMac(origin: HostRecord.thisMac.origin.url)
    private let server = MacComposerHost.server(
        recordID: "saved-server", hostID: "server:fixture", origin: URL(string: "https://fleet.example")!
    )

    private func target(
        _ host: MacComposerHost, _ destination: MacComposerDestination = .bot("bot"),
        _ threadId: String = "conversation", generation: UUID = UUID()
    ) -> MacComposerTarget {
        MacComposerTarget(
            generation: generation,
            address: MacComposerDraftAddress(host: host, destination: destination, threadId: threadId)
        )
    }

    private func file(_ name: String) -> PendingChatAttachment {
        PendingChatAttachment(name: name, mime: "text/plain", data: Data(name.utf8))
    }

    func testHostIdentityPreservesRenamesAndSeparatesEnrollments() throws {
        let origin = try HostOrigin("https://fleet.example")
        let hostID = "server:11111111-2222-4333-8444-555555555555"
        let record = HostRecord(name: "Fleet", origin: origin, hostId: hostID)
        var renamed = record
        renamed.name = "Renamed"
        XCTAssertEqual(MacComposerHost(record: record), MacComposerHost(record: renamed))
        XCTAssertNotEqual(MacComposerHost(record: record), MacComposerHost(record: HostRecord(
            name: record.name, origin: origin, hostId: hostID
        )))
        renamed.hostId = "server:aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        XCTAssertNotEqual(MacComposerHost(record: record), MacComposerHost(record: renamed))
        renamed.hostId = nil
        XCTAssertNil(MacComposerHost(record: renamed))
        var anotherLocalListener = HostRecord.thisMac
        anotherLocalListener.origin = try HostOrigin("http://127.0.0.1:8805")
        XCTAssertNotEqual(local, try XCTUnwrap(MacComposerHost(record: anotherLocalListener)))
    }

    func testDraftsSeparateHostsBotsRoomsAndRetainedThreads() {
        let main = target(local)
        let candidates = [
            main, target(server), target(local, .room("bot")),
            target(local, .bot("other-bot")), target(local, .bot("bot"), "retained"),
        ]
        var drafts = MacComposerDrafts()
        for (index, candidate) in candidates.enumerated() {
            drafts.update(candidate, whileCurrent: candidate) {
                $0.text = "draft \(index)"
                $0.attachments = [file("file-\(index)")]
            }
        }
        for (index, candidate) in candidates.enumerated() {
            let reconnected = MacComposerTarget(generation: UUID(), address: candidate.address)
            XCTAssertEqual(drafts[reconnected].text, "draft \(index)")
            XCTAssertEqual(drafts[reconnected].attachments.map(\.name), ["file-\(index)"])
        }
    }

    func testLateEditsAndAttachmentResultsRequireTheOriginalConnectionAndConversation() {
        let original = target(server)
        let reconnect = target(server)
        let otherBot = target(server, .bot("other-bot"), generation: original.generation)
        let otherHost = target(local, generation: original.generation)
        var drafts = MacComposerDrafts()
        drafts.update(original, whileCurrent: original) { $0.text = "original" }
        for current in [reconnect, otherBot, otherHost] {
            drafts.update(original, whileCurrent: current) {
                $0.text = "late dictation"
                $0.attachments = [file("late attachment")]
                $0.attachmentError = "late upload error"
            }
            XCTAssertEqual(drafts[original].text, "original")
            XCTAssertTrue(drafts[original].attachments.isEmpty)
            XCTAssertNil(drafts[original].attachmentError)
        }
        XCTAssertEqual(drafts[reconnect].text, "original")
        XCTAssertEqual(drafts[otherHost].text, "")
        XCTAssertEqual(drafts[otherBot].text, "")
    }

    func testAttachmentImportsFinishIndependentlyAndOnlyOnce() throws {
        let current = target(.nativeThisMac)
        var drafts = MacComposerDrafts()
        let first = try XCTUnwrap(drafts.beginImport(to: current, whileCurrent: current))
        let second = try XCTUnwrap(drafts.beginImport(to: current, whileCurrent: current))

        XCTAssertTrue(drafts.submission(to: current).hasPendingAttachmentImport)
        XCTAssertTrue(drafts.canAcceptImport(first, whileCurrent: current))
        XCTAssertTrue(drafts.canAcceptImport(second, whileCurrent: current))

        // A canceled or empty picker finishes without updating the shelf.
        drafts.finishImport(first)
        drafts.finishImport(first)
        XCTAssertFalse(drafts.canAcceptImport(first, whileCurrent: current))
        XCTAssertTrue(drafts.canAcceptImport(second, whileCurrent: current))
        XCTAssertTrue(drafts.submission(to: current).hasPendingAttachmentImport)
        XCTAssertTrue(drafts[current].attachments.isEmpty)

        drafts.finishImport(second)
        XCTAssertFalse(drafts.canAcceptImport(second, whileCurrent: current))
        XCTAssertFalse(drafts.submission(to: current).hasPendingAttachmentImport)
    }

    func testAttachmentImportPendingStateIsScopedToTheTargetAndConnection() throws {
        let original = target(.nativeThisMac)
        let other = target(.nativeThisMac, .bot("bot"), "other", generation: original.generation)
        let reconnect = target(.nativeThisMac)
        var drafts = MacComposerDrafts()
        drafts.update(original, whileCurrent: original) { $0.text = "/new" }
        let oldTicket = try XCTUnwrap(drafts.beginImport(to: original, whileCurrent: original))

        for current in [other, reconnect] {
            XCTAssertFalse(drafts.canAcceptImport(oldTicket, whileCurrent: current))
            XCTAssertFalse(drafts.submission(to: current).hasPendingAttachmentImport)
        }
        XCTAssertEqual(drafts[reconnect].text, "/new")
        let newTicket = try XCTUnwrap(drafts.beginImport(to: reconnect, whileCurrent: reconnect))
        drafts.finishImport(oldTicket)
        XCTAssertTrue(drafts.canAcceptImport(newTicket, whileCurrent: reconnect))
        XCTAssertTrue(drafts.submission(to: reconnect).hasPendingAttachmentImport)
        drafts.finishImport(newTicket)
        XCTAssertFalse(drafts.submission(to: reconnect).hasPendingAttachmentImport)
    }

    func testClearingDraftTextKeepsTheOpenPicker() throws {
        let current = target(.nativeThisMac)
        var drafts = MacComposerDrafts()
        drafts.update(current, whileCurrent: current) { $0.text = "draft" }
        let ticket = try XCTUnwrap(drafts.beginImport(to: current, whileCurrent: current))

        drafts.update(current, whileCurrent: current) { $0.text = "" }
        XCTAssertTrue(drafts.submission(to: current).hasPendingAttachmentImport)
        XCTAssertTrue(drafts.canAcceptImport(ticket, whileCurrent: current))
        let picked = file("notes.txt")
        drafts.update(current, whileCurrent: current) { $0.attachments.append(picked) }
        drafts.finishImport(ticket)
        XCTAssertFalse(drafts.submission(to: current).hasPendingAttachmentImport)
        XCTAssertEqual(drafts[current].attachments, [picked])
    }

    func testLateAcknowledgementConsumesOnlyTheOriginalSubmission() {
        let remote = target(server)
        let localTarget = target(local)
        let sentFile = file("sent")
        let laterFile = file("staged later")
        var drafts = MacComposerDrafts()
        drafts.update(remote, whileCurrent: remote) {
            $0.text = "server draft"
            $0.attachments = [sentFile]
            $0.attachmentError = "previous attempt refused"
        }
        let submission = drafts.submission(to: remote)
        // A refusal leaves the draft and files available for retry.
        XCTAssertEqual(drafts[remote].text, submission.text)
        XCTAssertEqual(drafts[remote].attachments, submission.attachments)
        drafts.update(remote, whileCurrent: remote) { $0.attachments.append(laterFile) }
        drafts.update(localTarget, whileCurrent: localTarget) {
            $0.text = "local draft"
            $0.attachments = [file("local file")]
        }
        drafts.didSend(submission)
        XCTAssertEqual(drafts[remote].text, "")
        XCTAssertEqual(drafts[remote].attachments, [laterFile])
        XCTAssertNil(drafts[remote].attachmentError)
        XCTAssertEqual(drafts[localTarget].text, "local draft")
        XCTAssertEqual(drafts[localTarget].attachments.map(\.name), ["local file"])
    }

    func testAcknowledgementPreservesReenteredTextAndLaterErrors() {
        let original = target(local)
        let reconnected = target(local)
        var drafts = MacComposerDrafts()
        drafts.update(original, whileCurrent: original) { $0.text = "same words" }
        let submission = drafts.submission(to: original)
        drafts.update(reconnected, whileCurrent: reconnected) { $0.text = "editing" }
        drafts.update(reconnected, whileCurrent: reconnected) {
            $0.text = "same words"
            $0.attachmentError = "new failure"
        }
        drafts.didSend(submission)
        XCTAssertEqual(drafts[reconnected].text, "same words")
        XCTAssertEqual(drafts[reconnected].attachmentError, "new failure")
    }

    func testSideQuestionAndQueueRecoveryKeepFilesWithTheirOwnConversation() {
        let original = target(server)
        let other = target(local)
        let staged = file("unsent")
        let takenBack = file("queued")
        var drafts = MacComposerDrafts()
        drafts.update(original, whileCurrent: original) {
            $0.text = "/btw question"
            $0.attachments = [staged]
        }
        let question = drafts.submission(to: original)
        drafts.didSend(question, includeAttachments: false)
        XCTAssertEqual(drafts[original].text, "")
        XCTAssertEqual(drafts[original].attachments, [staged])

        drafts.update(other, whileCurrent: other) { $0.text = "do not replace" }
        drafts.didTakeBack(original, text: "restored prompt", attachments: [takenBack])
        XCTAssertEqual(drafts[original].text, "restored prompt")
        XCTAssertEqual(drafts[original].attachments, [takenBack, staged])
        XCTAssertEqual(drafts[other].text, "do not replace")
        XCTAssertTrue(drafts[other].attachments.isEmpty)
    }

    func testOpaqueConversationIdentifiersCompareTheirWireBytes() {
        let first = target(local, .bot("café"), "café")
        let equivalentBotSpelling = target(local, .bot("cafe\u{301}"), first.threadId)
        let equivalentThreadSpelling = target(local, first.destination, "cafe\u{301}")
        XCTAssertEqual(Set([first.address, equivalentBotSpelling.address, equivalentThreadSpelling.address]).count, 3)
    }

    func testAnAcceptedDraftRetiresItsImportTicketAndCannotDispatchTwice() throws {
        let original = target(.nativeThisMac)
        let reconnect = target(.nativeThisMac)
        var drafts = MacComposerDrafts()
        let ticket = try XCTUnwrap(drafts.beginImport(to: original, whileCurrent: original))
        let item = file("draft-file")
        drafts.update(original, whileCurrent: original) { $0.attachments = [item] }
        let first = drafts.submission(to: original)
        XCTAssertTrue(drafts.canAcceptImport(ticket, whileCurrent: original))
        XCTAssertFalse(drafts.canAcceptImport(ticket, whileCurrent: reconnect))
        XCTAssertEqual(drafts[reconnect].attachments, [item])
        XCTAssertTrue(drafts[localTarget(matching: original)].attachments.isEmpty)

        XCTAssertTrue(drafts.beginSend(first, whileCurrent: original))
        let afterReconnect = drafts.submission(to: reconnect)
        XCTAssertFalse(drafts.beginSend(afterReconnect, whileCurrent: reconnect))
        drafts.didSend(first)
        drafts.finishSend(first)
        XCTAssertFalse(drafts.canAcceptImport(ticket, whileCurrent: original))
        XCTAssertFalse(drafts.isCurrent(afterReconnect, whileCurrent: reconnect))

        let next = try XCTUnwrap(drafts.beginImport(to: original, whileCurrent: original))
        drafts.finishImport(ticket)
        XCTAssertFalse(drafts.canAcceptImport(ticket, whileCurrent: original))
        XCTAssertTrue(drafts.canAcceptImport(next, whileCurrent: original))
        XCTAssertTrue(drafts.submission(to: original).hasPendingAttachmentImport)
        drafts.finishImport(next)
        XCTAssertFalse(drafts.submission(to: original).hasPendingAttachmentImport)
    }

    func testAcknowledgementRetiresOnlyReadsCapturedByThatSubmission() throws {
        let address = target(.nativeThisMac)
        let reconnect = target(.nativeThisMac)
        var drafts = MacComposerDrafts()
        drafts.update(address, whileCurrent: address) { $0.text = "send" }
        let original = try XCTUnwrap(drafts.beginImport(to: address, whileCurrent: address))
        let sent = drafts.submission(to: address)
        XCTAssertTrue(drafts.beginSend(sent, whileCurrent: address))

        let later = try XCTUnwrap(drafts.beginImport(to: address, whileCurrent: address))
        let replacement = try XCTUnwrap(drafts.beginImport(to: reconnect, whileCurrent: reconnect))
        drafts.didSend(sent)
        drafts.finishSend(sent)
        XCTAssertFalse(drafts.canAcceptImport(original, whileCurrent: address))
        XCTAssertTrue(drafts.canAcceptImport(later, whileCurrent: address))
        XCTAssertTrue(drafts.canAcceptImport(replacement, whileCurrent: reconnect))
        drafts.finishImport(later)
        XCTAssertFalse(drafts.submission(to: address).hasPendingAttachmentImport)
        XCTAssertTrue(drafts.submission(to: reconnect).hasPendingAttachmentImport)
        let item = file("later")
        drafts.update(reconnect, whileCurrent: reconnect) { $0.attachments.append(item) }
        drafts.finishImport(replacement)
        XCTAssertEqual(drafts[reconnect].attachments, [item])
        XCTAssertFalse(drafts.submission(to: reconnect).hasPendingAttachmentImport)
    }

    func testReplacingAnImportInvalidatesTheEarlierSubmissionEvenIfAnotherReadIsPending() throws {
        let address = target(server)
        var drafts = MacComposerDrafts()
        drafts.update(address, whileCurrent: address) { $0.text = "prompt" }
        let old = try XCTUnwrap(drafts.beginImport(to: address, whileCurrent: address))
        let submission = drafts.submission(to: address)
        drafts.finishImport(old)
        let replacement = try XCTUnwrap(drafts.beginImport(to: address, whileCurrent: address))
        XCTAssertFalse(drafts.beginSend(submission, whileCurrent: address))
        XCTAssertTrue(drafts.canAcceptImport(replacement, whileCurrent: address))
    }

    func testTakingBackAQueuedMessageKeepsThePickerAndFencesAnOlderSendAcknowledgement() throws {
        let address = target(server)
        let restoredFile = file("queued attachment")
        let pickedFile = file("still loading")
        var drafts = MacComposerDrafts()
        drafts.update(address, whileCurrent: address) {
            $0.text = "current draft"
            $0.attachments = [restoredFile]
        }
        let olderSend = drafts.submission(to: address)
        XCTAssertTrue(drafts.beginSend(olderSend, whileCurrent: address))
        let picker = try XCTUnwrap(drafts.beginImport(to: address, whileCurrent: address))

        drafts.didTakeBack(address, text: "queued prompt", attachments: [restoredFile])
        XCTAssertTrue(drafts.canAcceptImport(picker, whileCurrent: address))
        XCTAssertFalse(drafts.isCurrent(olderSend, whileCurrent: address))
        drafts.didSend(olderSend)
        drafts.finishSend(olderSend)

        XCTAssertTrue(drafts.canAcceptImport(picker, whileCurrent: address))
        XCTAssertEqual(drafts[address].text, "queued prompt\n\ncurrent draft")
        XCTAssertEqual(drafts[address].attachments, [restoredFile])
        drafts.update(address, whileCurrent: address) { $0.attachments.append(pickedFile) }
        XCTAssertEqual(drafts[address].attachments, [restoredFile, pickedFile])
    }

    func testTakingBackAQueuedMessageDoesNotReviveARetiredPicker() throws {
        let address = target(server)
        var drafts = MacComposerDrafts()
        drafts.update(address, whileCurrent: address) { $0.text = "message being sent" }
        let retiredPicker = try XCTUnwrap(drafts.beginImport(to: address, whileCurrent: address))
        let delivered = drafts.submission(to: address)
        XCTAssertTrue(drafts.beginSend(delivered, whileCurrent: address))
        drafts.didSend(delivered)
        drafts.finishSend(delivered)
        XCTAssertFalse(drafts.canAcceptImport(retiredPicker, whileCurrent: address))

        drafts.didTakeBack(address, text: "queued prompt", attachments: [file("queued attachment")])
        let newPicker = try XCTUnwrap(drafts.beginImport(to: address, whileCurrent: address))
        drafts.didSend(delivered)
        XCTAssertEqual(drafts[address].text, "queued prompt")
        XCTAssertEqual(drafts[address].attachments.count, 1)
        XCTAssertFalse(drafts.canAcceptImport(retiredPicker, whileCurrent: address))
        XCTAssertTrue(drafts.canAcceptImport(newPicker, whileCurrent: address))

        let recovered = drafts.submission(to: address)
        XCTAssertTrue(drafts.beginSend(recovered, whileCurrent: address))
        drafts.didSend(recovered)
        drafts.finishSend(recovered)
        XCTAssertFalse(drafts.canAcceptImport(newPicker, whileCurrent: address))
    }

    func testCopyPathUsesTheOriginalHostAndOpaqueConversationScope() throws {
        let original = target(.nativeThisMac, .bot("bot/room"), "parent")
        let reconnect = target(.nativeThisMac, original.destination, original.threadId)
        let sameSlashes = target(.nativeThisMac, .bot("bot"), "room/parent")
        let originalURL = URL(fileURLWithPath: "/Users/example/Selected Notes.txt")
        let source = try XCTUnwrap(PendingChatAttachment.LocalSource(fileURL: originalURL, context: original.address.attachmentCopyContext))
        let item = PendingChatAttachment(name: "Selected Notes.txt", mime: "text/plain", data: Data([65]), localSource: source)
        var drafts = MacComposerDrafts()
        drafts.didTakeBack(original, text: "Restored", attachments: [item])
        let restored = try XCTUnwrap(drafts[reconnect].attachments.first?.localSource)
        XCTAssertEqual(restored.path(in: reconnect.address.attachmentCopyContext), originalURL.path)
        XCTAssertNil(restored.path(in: sameSlashes.address.attachmentCopyContext))
        XCTAssertNil(restored.path(in: localTarget(matching: original).address.attachmentCopyContext))
        XCTAssertNil(restored.path(in: target(server, original.destination, original.threadId).address.attachmentCopyContext))
        XCTAssertNil(PendingChatAttachment.LocalSource(fileURL: URL(string: "https://example.invalid/notes.txt")!, context: original.address.attachmentCopyContext))
    }

    private func localTarget(matching value: MacComposerTarget) -> MacComposerTarget {
        target(local, value.destination, value.threadId, generation: value.generation)
    }
}
