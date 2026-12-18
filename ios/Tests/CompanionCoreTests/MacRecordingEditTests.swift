import Foundation
import Testing
@testable import CompanionCore

struct MacRecordingEditTests {
    private let origin = URL(string: "https://harness.example.invalid")!

    private func target(
        generation: UUID = UUID(),
        thread: String = "conversation",
        host: MacComposerHost? = nil
    ) -> MacComposerTarget {
        .init(generation: generation, address: .init(
            host: host ?? .server(recordID: "host-record", hostID: "host", origin: origin),
            destination: .bot("bot"), threadId: thread
        ))
    }

    private func recording() -> Message {
        var row = Message(id: "saved", role: .user, kind: .text, at: 1)
        row.text = "Original message"
        row.recording = .init(path: "/api/attachments/one.wav", transcript: "Original words")
        return row
    }

    @Test func editorRequiresExactRecordedRowAndConnection() throws {
        let target = target()
        var row = recording()
        row.recordingReview = .init(correction: "\u{E9}", comment: nil, updatedAt: 2)
        let edit = try #require(MacRecordingEdit(message: row, target: target))
        #expect(edit.transcript == "Original words")
        #expect(edit.matches(target: target, message: row))
        #expect(!edit.matches(target: self.target(), message: row))
        #expect(!edit.matches(target: self.target(generation: target.generation, thread: "other"), message: row))
        let separateHost = self.target(generation: target.generation, host: .server(
            recordID: "host-record", hostID: "other", origin: origin
        ))
        #expect(!edit.matches(target: separateHost, message: row))
        #expect(MacRecordingEdit(message: row, target: self.target(host: .thisMac(origin: origin))) != nil)
        #expect(MacRecordingEdit(message: row, target: self.target(host: .nativeThisMac)) == nil)

        var replacement = row
        replacement.at = 2
        #expect(!edit.matches(target: target, message: replacement))
        replacement = row
        replacement.recordingReview?.correction = "e\u{301}"
        #expect(!edit.matches(target: target, message: replacement))
        replacement = row
        replacement.recordingReview?.comment = ""
        #expect(!edit.matches(target: target, message: replacement))
        replacement = row
        replacement.recording?.transcript = "Changed words"
        #expect(!edit.matches(target: target, message: replacement))
        replacement = row
        replacement.queued = true
        #expect(MacRecordingEdit(message: replacement, target: target) == nil)
        replacement = row
        replacement.role = .bot
        #expect(MacRecordingEdit(message: replacement, target: target) == nil)
        for unsafe in ["/api/attachments/../one.wav", "/api/attachments/%2fone.wav",
                       "/api/attachments/one.wav\n", "/api/attachments/one.wav?other",
                       "https://harness.example.invalid/api/attachments/one.wav"] {
            replacement = row
            replacement.recording?.path = unsafe
            #expect(MacRecordingEdit(message: replacement, target: target) == nil)
        }
    }

    @Test func correctionAndCommentUseUTF16LimitsAndCanBeCleared() throws {
        var row = recording()
        row.recordingReview = .init(correction: "Correction", comment: "Comment", updatedAt: 2)
        let edit = try #require(MacRecordingEdit(message: row, target: target()))
        #expect(!edit.canSave(correction: "Correction", comment: "Comment"))
        #expect(edit.canSave(correction: "", comment: ""))
        let maximum = String(repeating: "😀", count: 6_000)
        #expect(edit.canSave(correction: maximum, comment: maximum))
        #expect(!edit.canSave(correction: maximum + "a", comment: ""))
        #expect(!edit.canSave(correction: "", comment: maximum + "a"))
    }

    @Test func capturedWireLimitsMatchTheHarness() throws {
        let target = target(thread: String(repeating: "t", count: 128))
        var row = recording()
        row.id = String(repeating: "m", count: 128)
        row.recording?.path = "/api/attachments/" + String(repeating: "x", count: 235) + ".wav"
        row.at = 0
        row.recordingReview = .init(correction: nil, comment: nil, updatedAt: 9_007_199_254_740_991)
        #expect(MacRecordingEdit(message: row, target: target) != nil)
        #expect(MacRecordingEdit(message: row, target: self.target(thread: target.threadId + "a")) == nil)
        var invalid = row
        invalid.id += "a"
        #expect(MacRecordingEdit(message: invalid, target: target) == nil)
        invalid = row
        invalid.recording?.path = "/api/attachments/" + String(repeating: "x", count: 236) + ".wav"
        #expect(MacRecordingEdit(message: invalid, target: target) == nil)
        invalid = row
        invalid.recordingReview?.updatedAt = 9_007_199_254_740_992
        #expect(MacRecordingEdit(message: invalid, target: target) == nil)
    }

    @Test func receiptUpdatesOnlyTheUniqueRecordingDespiteUnrelatedFrames() throws {
        let row = recording()
        let target = target()
        let edit = try #require(MacRecordingEdit(message: row, target: target))
        let receipt = RecordingReview(correction: "Edited", comment: "", updatedAt: 2)
        var state = CompanionState()
        state.messages[target.threadId] = [row]
        let token = state.hydrationToken
        var patch = row
        patch.replyToId = "quote-after-submit"
        state.apply(.messagePatch(threadId: target.threadId, message: patch))
        #expect(state.hydrationToken != token)

        let confirmed = state.confirmRecordingEdit(edit, review: receipt, ifUnchangedSince: token)
        #expect(confirmed)
        patch.recordingReview = receipt
        #expect(state.transcript(forThread: target.threadId) == [patch])
        let alreadyConfirmedToken = state.hydrationToken
        let repeated = state.confirmRecordingEdit(edit, review: receipt, ifUnchangedSince: token)
        #expect(repeated)
        #expect(state.hydrationToken == alreadyConfirmedToken)

        var otherReducer = CompanionState()
        otherReducer.messages[target.threadId] = [patch]
        let wrongReducer = otherReducer.confirmRecordingEdit(edit, review: receipt, ifUnchangedSince: token)
        #expect(!wrongReducer)
        state.messages[target.threadId] = [patch, patch]
        let duplicate = state.confirmRecordingEdit(edit, review: receipt, ifUnchangedSince: token)
        #expect(!duplicate)
    }

    @Test func streamedConfirmationWinsButConflictingReviewCannotBeOverwritten() throws {
        let row = recording()
        let target = target()
        let edit = try #require(MacRecordingEdit(message: row, target: target))
        let receipt = RecordingReview(correction: "Edited", comment: "", updatedAt: 2)
        var state = CompanionState()
        state.messages[target.threadId] = [row]
        let token = state.hydrationToken
        var patch = row
        patch.recordingReview = receipt
        state.apply(.messagePatch(threadId: target.threadId, message: patch))
        let streamed = state.confirmRecordingEdit(edit, review: receipt, ifUnchangedSince: token)
        #expect(streamed)

        patch.recordingReview?.updatedAt = 3
        state.apply(.messagePatch(threadId: target.threadId, message: patch))
        let conflict = state.confirmRecordingEdit(edit, review: receipt, ifUnchangedSince: token)
        #expect(!conflict)
        #expect(state.transcript(forThread: target.threadId) == [patch])
    }
}
