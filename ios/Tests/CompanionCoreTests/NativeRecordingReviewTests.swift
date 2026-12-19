import Foundation
import Testing
@testable import CompanionCore

@Suite("Native Mac Recording Reviews")
struct NativeRecordingReviewTests {
    private let botID = "bot-a"
    private let threadID = "thread-a"
    private let recording = #"{"path":"/api/attachments/15d49a32-4e15-4fdb-b8a0-81b3011ac90f.wav","mime":"audio/wav","engine":"apple-on-device","transcript":"Original speech","futureAudioField":{"keep":true}}"#

    @Test("An Imported Review Survives Reopening Without Changing the Recording or Its Neighbor")
    func persistsReviewWithoutChangingOtherFields() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("recordings.sqlite").path
        let before = row(metadata: #"{"recording":\#(recording),"recordingReview":{"correction":"Earlier review","comment":null,"updatedAt":2,"future":"keep"},"reactions":[{"emoji":"👍","by":"user"}],"future":{"value":9007199254740993}}"#)
        let adjacent = MessageRecord(
            id: "adjacent", threadId: threadID, role: "user", content: "Adjacent recording", createdAt: 13,
            metadataJSON: #"{"recording":{"path":"/api/attachments/2fb2c4cd-a2d9-4fb9-86be-7a8a06d594b4.wav","mime":"audio/wav","engine":"apple-on-device","transcript":"Adjacent speech"}}"#
        )
        let original = try #require(NativeDesktopFleetSource.message(from: before))
        let edit = try makeEdit(for: original)
        #expect(edit.transcript == "Original speech")
        #expect(edit.correction == "Earlier review")
        let correction = "Corrected résumé"
        let comment = "Keep this line.\u{00A0} Keep the next one too."
        let receipt: RecordingReview
        do {
            let database = try await store(path)
            try await database.insertMessagesBatch([before, adjacent])
            receipt = try await database.saveNativeRecordingReview(edit, correction: correction, comment: comment)
            #expect(receipt.correction == correction)
            #expect(receipt.comment == comment)
            #expect(receipt.updatedAt > 2)
        }

        let reopened = try DatabaseService(path: path)
        let saved = try #require(try await reopened.loadMessage(id: before.id))
        let metadata = try #require(saved.metadataJSON)
        #expect(saved.threadId == before.threadId)
        #expect(saved.content == before.content)
        #expect(saved.role == before.role)
        #expect(saved.kind == before.kind)
        #expect(saved.createdAt == before.createdAt)
        #expect(saved.model == before.model)
        #expect(saved.activeLeafId == before.activeLeafId)
        try expectOtherJSONFieldsUnchanged(before: try #require(before.metadataJSON), after: metadata)
        let reviewFields = try #require(StoredTranscriptMessage.object(metadata)?["recordingReview"] as? [String: Any])
        #expect(reviewFields["future"] as? String == "keep")
        var expected = original
        expected.recordingReview = receipt
        #expect(NativeDesktopFleetSource.message(from: saved) == expected)
        #expect(try await reopened.loadMessage(id: adjacent.id) == adjacent)

        await #expect(throws: (any Error).self) {
            _ = try await reopened.saveNativeRecordingReview(edit, correction: "Stale correction", comment: "")
        }
        #expect(try await reopened.loadMessage(id: before.id) == saved)
        let fresh = try makeEdit(for: try #require(NativeDesktopFleetSource.message(from: saved)))
        let cleared = try await reopened.saveNativeRecordingReview(fresh, correction: "", comment: "")
        #expect(cleared.correction == "")
        #expect(cleared.comment == "")
        let afterClear = try #require(try await reopened.loadMessage(id: before.id))
        expected.recordingReview = cleared
        #expect(NativeDesktopFleetSource.message(from: afterClear) == expected)
        #expect(try await reopened.loadMessage(id: adjacent.id) == adjacent)
    }

    @Test("A Legacy Recording Envelope Keeps Its Storage Shape and Unrelated Fields")
    func patchesLegacyEnvelope() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try await store(folder.appendingPathComponent("recordings.sqlite").path)
        let before = row(content: #"{"id":"recording","at":12,"role":"user","kind":"text","text":null,"recording":\#(recording),"future":["keep",9007199254740993]}"#)
        try await database.insertMessage(before)
        let original = try #require(NativeDesktopFleetSource.message(from: before))
        #expect(original.text == nil)
        let edit = try makeEdit(for: original)
        let receipt = try await database.saveNativeRecordingReview(edit, correction: "Legacy correction", comment: "")

        let saved = try #require(try await database.loadMessage(id: before.id))
        #expect(saved.metadataJSON == nil)
        try expectOtherJSONFieldsUnchanged(before: before.content, after: saved.content)
        var expected = original
        expected.recordingReview = receipt
        #expect(NativeDesktopFleetSource.message(from: saved) == expected)
    }

    @Test("Only One Review Captured From the Same State Can Commit Across Two Connections")
    func serializesCompetingReviews() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("recordings.sqlite").path
        let first = try await store(path)
        let before = row(metadata: #"{"recording":\#(recording)}"#)
        try await first.insertMessage(before)
        let second = try DatabaseService(path: path)
        let firstRecord = try #require(try await first.loadMessage(id: before.id))
        let secondRecord = try #require(try await second.loadMessage(id: before.id))
        let firstEdit = try makeEdit(for: try #require(NativeDesktopFleetSource.message(from: firstRecord)))
        let secondEdit = try makeEdit(for: try #require(NativeDesktopFleetSource.message(from: secondRecord)))

        async let left = try? first.saveNativeRecordingReview(firstEdit, correction: "First correction", comment: "")
        async let right = try? second.saveNativeRecordingReview(secondEdit, correction: "Second correction", comment: "")
        let (leftReceipt, rightReceipt) = await (left, right)
        let receipts = [leftReceipt, rightReceipt].compactMap { $0 }
        try #require(receipts.count == 1)
        let saved = try #require(try await first.loadMessage(id: before.id))
        #expect(NativeDesktopFleetSource.message(from: saved)?.recordingReview == receipts[0])
        #expect(try await second.loadMessage(id: before.id) == saved)
    }

    enum OwnerChange: CaseIterable, Sendable {
        case hidden, archived, reassigned
    }

    @Test("A Review Cannot Change a Recording After Its Conversation Loses Eligibility", arguments: OwnerChange.allCases)
    func refusesChangedOwner(_ change: OwnerChange) async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try await store(folder.appendingPathComponent("recordings.sqlite").path)
        let before = row(metadata: #"{"recording":\#(recording)}"#)
        try await database.insertMessage(before)
        let edit = try makeEdit(for: try #require(NativeDesktopFleetSource.message(from: before)))
        switch change {
        case .hidden:
            try await database.upsertBot(botRecord(id: botID, thread: threadID, hidden: true))
        case .archived:
            let task = try await database.setDesktopThreadArchived(
                botId: botID, threadId: threadID, expectedArchivedAt: nil, archived: true
            )
            #expect(task.archivedAt != nil)
        case .reassigned:
            try await database.upsertBot(botRecord(id: "bot-b", thread: "thread-b"))
            try await database.upsertThread(.init(id: threadID, title: "Reassigned", botId: "bot-b"))
        }

        await #expect(throws: (any Error).self) {
            _ = try await database.saveNativeRecordingReview(edit, correction: "Refused correction", comment: "")
        }
        #expect(try await database.loadMessage(id: before.id) == before)
    }

    @Test("Malformed Metadata and an Unreadable Review Are Preserved on Refusal")
    func refusesMalformedMetadata() async throws {
        let folder = try makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let database = try await store(folder.appendingPathComponent("recordings.sqlite").path)
        let valid = row(metadata: #"{"recording":\#(recording)}"#)
        try await database.insertMessage(valid)
        let edit = try makeEdit(for: try #require(NativeDesktopFleetSource.message(from: valid)))
        for malformed in [
            #"{"recording":\#(recording),"future":"keep""#,
            #"{"recording":\#(recording),"recordingReview":"unreadable","future":"keep"}"#,
        ] {
            let before = row(metadata: malformed)
            try await database.insertMessage(before)
            await #expect(throws: (any Error).self) {
                _ = try await database.saveNativeRecordingReview(edit, correction: "Refused correction", comment: "")
            }
            #expect(try await database.loadMessage(id: before.id) == before)
        }
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func store(_ path: String) async throws -> DatabaseService {
        let database = try DatabaseService(path: path)
        try await database.upsertBot(botRecord(id: botID, thread: threadID))
        try await database.upsertThread(.init(id: threadID, title: "Fixture", botId: botID))
        return database
    }

    private func botRecord(id: String, thread: String, hidden: Bool = false) -> StoredBotRecord {
        let raw = ##"{"id":"\##(id)","threadId":"\##(thread)","name":"Fixture","title":"Assistant","description":"","notifications":false,"color":"#332255","unread":false,"hidden":\##(hidden),"modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1}"##
        return .init(id: id, name: "Fixture", threadId: thread, createdAt: 1, rawJSON: raw)
    }

    private func row(content: String = "Original message", metadata: String? = nil) -> MessageRecord {
        .init(id: "recording", threadId: threadID, role: "user", content: content, createdAt: 12,
              model: "fixture-engine", metadataJSON: metadata)
    }

    private func makeEdit(for message: Message) throws -> MacRecordingEdit {
        let target = MacComposerTarget(generation: UUID(), address: .init(
            host: .nativeThisMac, destination: .bot(botID), threadId: threadID
        ))
        return try #require(MacRecordingEdit(message: message, target: target))
    }

    private func expectOtherJSONFieldsUnchanged(before: String, after: String) throws {
        let original = try #require(StoredTranscriptMessage.object(before)).filter { $0.key != "recordingReview" }
        let saved = try #require(StoredTranscriptMessage.object(after)).filter { $0.key != "recordingReview" }
        #expect(try JSONSerialization.data(withJSONObject: saved, options: .sortedKeys) ==
            JSONSerialization.data(withJSONObject: original, options: .sortedKeys))
    }
}
