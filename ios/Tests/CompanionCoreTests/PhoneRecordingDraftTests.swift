import Foundation
import XCTest
@testable import CompanionCore

private func savedVoice() -> Message {
    var row = Message(id: "original", role: .user, kind: .text, at: 100)
    row.recording = IncomingRecording(path: "/api/attachments/original.wav", transcript: "Saved words")
    row.recordingReview = RecordingReview(correction: "Before", comment: "Note", updatedAt: 101)
    return row
}

private final class RecordingReceiptProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(request.httpMethod, "PATCH")
        XCTAssertEqual(url.path, "/api/threads/phone/messages/original/recording-review")
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        var row = savedVoice()
        row.recordingReview = RecordingReview(correction: "After", comment: "", updatedAt: 102)
        var status = 200
        var destination = url
        switch url.host {
        case "success.example": break
        case "partial.example": status = 206
        case "other.example": destination = url.appendingPathComponent("wrong")
        case "message.example": row.id = "other"
        case "missing.example": row.recordingReview = nil
        case "changed.example": row.recordingReview?.comment = "Old"
        default: XCTFail("Unexpected request")
        }
        let http = HTTPURLResponse(url: destination, statusCode: status, httpVersion: nil,
                                   headerFields: ["Content-Type": "application/json"])!
        let body = try! JSONEncoder().encode(["message": row])
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class PhoneRecordingDraftTests: XCTestCase {
    func testDraftKeepsBothFieldsAndChecksUTF16BeforeSending() throws {
        var draft = try XCTUnwrap(PhoneRecordingDraft(threadID: "phone", message: savedVoice()))
        XCTAssertEqual(draft.correction, "Before")
        XCTAssertEqual(draft.comment, "Note")
        XCTAssertFalse(draft.hasChanges)
        draft.correction = ""
        XCTAssertTrue(draft.hasChanges)
        draft.comment = String(repeating: "🧪", count: 6_000)
        XCTAssertTrue(draft.withinLimit)
        draft.comment.append("x")
        XCTAssertFalse(draft.withinLimit)
        XCTAssertNil(PhoneRecordingDraft(threadID: "../other", message: savedVoice()))
        var row = savedVoice()
        row.queued = true
        XCTAssertNil(PhoneRecordingDraft(threadID: "phone", message: row))
    }

    func testFailureKeepsTheDraftAndAReceiptPreservesUnrelatedNewerFields() throws {
        var draft = try XCTUnwrap(PhoneRecordingDraft(threadID: "phone", message: savedVoice()))
        draft.correction = "After"
        draft.comment = "caf\u{E9}"
        var receipt = savedVoice()
        receipt.recordingReview = RecordingReview(correction: draft.correction, comment: draft.comment, updatedAt: 102)
        var current = savedVoice()
        current.replyToId = "new-quote"
        let merged = try XCTUnwrap(draft.verifiedMessage(from: receipt, current: current))
        XCTAssertEqual(merged.replyToId, "new-quote")
        XCTAssertEqual(merged.recordingReview, receipt.recordingReview)
        XCTAssertEqual(draft.verifiedMessage(from: receipt, current: merged), merged)
        current.recordingReview?.updatedAt = 103
        XCTAssertNil(draft.verifiedMessage(from: receipt, current: current))
        current = savedVoice()
        receipt.recordingReview?.comment = "cafe\u{301}"
        XCTAssertNil(draft.verifiedMessage(from: receipt, current: current))
        XCTAssertEqual(draft.correction, "After")
        XCTAssertEqual(Array(draft.comment.utf8), Array("caf\u{E9}".utf8))
    }

    func testChangedRecordingCannotConfirmOrStartAnotherSave() throws {
        var draft = try XCTUnwrap(PhoneRecordingDraft(threadID: "phone", message: savedVoice()))
        draft.comment = "After"
        var receipt = savedVoice()
        receipt.recordingReview = RecordingReview(correction: "Before", comment: "After", updatedAt: 102)
        for key in ["path", "transcript", "time", "role", "id"] {
            var changed = savedVoice()
            switch key {
            case "path": changed.recording?.path = "/api/attachments/other.wav"
            case "transcript": changed.recording?.transcript = "Other words"
            case "time": changed.at += 1
            case "role": changed.role = .bot
            default: changed.id = "another"
            }
            XCTAssertFalse(draft.matches(changed))
            XCTAssertNil(draft.verifiedMessage(from: receipt, current: changed))
            changed.recordingReview = receipt.recordingReview
            XCTAssertNil(draft.verifiedMessage(from: changed, current: savedVoice()))
        }
    }

    @MainActor
    func testOnlyADirectExactMessageCanConfirmThePhonePatch() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingReceiptProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        for host in ["success", "partial", "other", "message", "missing", "changed"] {
            let origin = try XCTUnwrap(Connection.parse("https://\(host).example"))
            let client = CompanionClient(connection: origin, token: "fixture", session: session)
            do {
                let row = try await client.reviewRecording(threadId: "phone", messageId: "original",
                                                           correction: "After", comment: "")
                XCTAssertEqual(host, "success")
                XCTAssertEqual(row.recordingReview?.updatedAt, 102)
            } catch {
                XCTAssertNotEqual(host, "success")
            }
        }
    }
}
