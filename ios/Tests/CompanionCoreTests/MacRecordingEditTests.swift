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

    private func task(_ id: String) throws -> BotTask {
        let json = #"{"threadId":"\#(id)","title":"Sample","createdAt":1}"#
        return try JSONDecoder().decode(BotTask.self, from: Data(json.utf8))
    }

    @Test func roomTaskCanPlayWithNoDocumentFeedbackRoute() throws {
        let target = MacComposerTarget(generation: UUID(), address: .init(
            host: .server(recordID: "host-record", hostID: "host", origin: origin),
            destination: .room("room"), threadId: "task"
        ))
        var room = Room(id: "room", threadId: "main", name: "Sample", memberIds: ["bot"],
                        defaultResponder: .init(kind: "member", botId: "bot"), bulletin: "",
                        unread: false, createdAt: 1)
        let row = recording()
        let clip = try #require(MacSavedRecording(message: row, target: target))
        var state = CompanionState()
        state.messages["task"] = [row]
        room.tasks = [try task("task")]
        state.rooms = [room]
        let current = try #require(MacRecordingTranscript(target: target, state: state))
        #expect(current.message(for: clip, editing: false)?.id == "saved")
        #expect(current.message(for: clip, editing: true)?.id == "saved")

        room.tasks?[0].archivedAt = 2
        state.rooms = [room]
        let archived = try #require(MacRecordingTranscript(target: target, state: state))
        #expect(archived.message(for: clip, editing: false)?.id == "saved")
        #expect(archived.message(for: clip, editing: true) == nil)
        room.tasks = []
        state.rooms = [room]
        #expect(MacRecordingTranscript(target: target, state: state) == nil)
        room.tasks = [try task("task"), try task("task")]
        state.rooms = [room]
        #expect(MacRecordingTranscript(target: target, state: state) == nil)
    }

    @Test func editingRequiresAnActiveOrUnambiguousRecordingPath() throws {
        let url = try #require(
            Bundle.module.url(forResource: "bots-paged", withExtension: "json", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "bots-paged", withExtension: "json")
        )
        var bot = try JSONDecoder().decode(Fleet.self, from: Data(contentsOf: url)).bots[0]
        bot.id = "bot"
        bot.hidden = false
        bot.threadId = "conversation"
        bot.tasks = [try task("conversation")]
        let target = target()
        let root = Message(id: "root", role: .user, kind: .text, at: 0)
        var row = recording()
        row.parentId = root.id
        var sibling = Message(id: "sibling", role: .user, kind: .text, at: 2)
        sibling.parentId = root.id
        let clip = try #require(MacSavedRecording(message: row, target: target))
        var state = CompanionState()
        state.messages["conversation"] = [root, row, sibling]
        bot.activeLeafId = sibling.id
        state.bots = [bot]
        let other = try #require(MacRecordingTranscript(target: target, state: state))
        #expect(other.message(for: clip, editing: true) == nil)
        #expect(other.message(for: clip, editing: false) == nil)
        bot.activeLeafId = row.id
        state.bots = [bot]
        let active = try #require(MacRecordingTranscript(target: target, state: state))
        #expect(active.message(for: clip, editing: true)?.id == row.id)

        bot.activeLeafId = nil
        state.bots = [bot]
        #expect(MacRecordingTranscript(target: target, state: state) == nil)
        state.messages["conversation"] = [root, row]
        let linear = try #require(MacRecordingTranscript(target: target, state: state))
        #expect(linear.message(for: clip, editing: false)?.id == row.id)
        #expect(linear.message(for: clip, editing: true) == nil)
        bot.activeLeafId = "not-in-page"
        state.bots = [bot]
        let missing = try #require(MacRecordingTranscript(target: target, state: state))
        #expect(missing.message(for: clip, editing: false) == nil)
        #expect(missing.message(for: clip, editing: true) == nil)

        bot.threadId = "different"
        state.bots = [bot]
        state.messages["conversation"] = [root, row, sibling]
        let branched = try #require(MacRecordingTranscript(target: target, state: state))
        #expect(branched.message(for: clip, editing: true) == nil)
        #expect(branched.message(for: clip, editing: false)?.id == row.id)
        state.messages["conversation"] = [root, row]
        let retained = try #require(MacRecordingTranscript(target: target, state: state))
        #expect(retained.message(for: clip, editing: true)?.id == row.id)
        state.messages["conversation"] = [row, row]
        #expect(MacRecordingTranscript(target: target, state: state) == nil)
    }

    @Test func nativeRecordingEditorRequiresTheCurrentRecordingAndNeverUsesAHostedOrigin() throws {
        let target = target(host: .nativeThisMac)
        var row = recording()
        row.recording?.path = "/api/attachments/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee.wav"
        let edit = try #require(MacRecordingEdit(message: row, target: target))
        #expect(edit.origin == nil)
        let raw = ##"{"id":"bot","threadId":"conversation","name":"Fixture","title":"Assistant","description":"","notifications":false,"color":"#332255","unread":false,"modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1}"##
        var bot = try JSONDecoder().decode(Bot.self, from: Data(raw.utf8))
        var state = CompanionState()
        state.hydrate(Fleet(bots: [bot], groups: [], usesChronologicalTranscript: true))
        state.messages[target.threadId] = [row]
        let current = try #require(MacRecordingTranscript(target: target, state: state))
        #expect(current.message(for: edit.reference, editing: true)?.id == row.id)
        var replacement = row
        replacement.text = "Changed message"
        #expect(!edit.matches(target: target, message: replacement))
        bot.activeLeafId = "sibling"
        state.bots = [bot]
        state.messages[target.threadId] = [row, Message(id: "sibling", role: .user, kind: .text, at: 2)]
        let other = try #require(MacRecordingTranscript(target: target, state: state))
        #expect(other.message(for: edit.reference, editing: true) == nil)
        #expect(other.message(for: edit.reference, editing: false)?.id == row.id)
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
