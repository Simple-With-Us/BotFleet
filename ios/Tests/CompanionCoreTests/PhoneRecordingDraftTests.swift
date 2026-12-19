import Foundation
import XCTest
@testable import CompanionCore

private func savedVoice() -> Message {
    var row = Message(id: "original", role: .user, kind: .text, at: 100)
    row.recording = IncomingRecording(path: "/api/attachments/original.wav", transcript: "Saved words")
    row.recordingReview = RecordingReview(correction: "Before", comment: "Note", updatedAt: 101)
    return row
}

private func unreviewedVoice() -> Message {
    var row = savedVoice()
    row.recordingReview = nil
    return row
}

private final class RecordingReceiptProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else {
            XCTFail("Request URL is missing")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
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
        case "scoped-present.example":
            assertScopedBody(previous: true)
        case "scoped-absent.example":
            row = unreviewedVoice()
            row.recordingReview = RecordingReview(correction: "After", comment: "", updatedAt: 102)
            assertScopedBody(previous: false)
        case "scoped-conflict.example":
            assertScopedBody(previous: true)
            status = 409
        case "scoped-uncertain.example":
            assertScopedBody(previous: true)
            status = 200
            row.recordingReview = nil
        case "legacy.example":
            assertLegacyBody()
        default: XCTFail("Unexpected request")
        }
        guard let http = HTTPURLResponse(url: destination, statusCode: status, httpVersion: nil,
                                         headerFields: ["Content-Type": "application/json"]),
              let body = try? JSONEncoder().encode(["message": row]) else {
            XCTFail("Could not build fixture response")
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    private func requestJSON() -> [String: Any]? {
        var data = Data()
        if let body = request.httpBody {
            data = body
        } else if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1_024)
            while true {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count >= 0 else { return nil }
                if count == 0 { break }
                data.append(buffer, count: count)
            }
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func assertScopedBody(previous: Bool) {
        guard let body = requestJSON(), let edit = body["recordingEdit"] as? [String: Any] else {
            XCTFail("Missing scoped recordingEdit body")
            return
        }
        XCTAssertEqual(Set(body.keys), ["recordingEdit"])
        var keys: Set<String> = ["expectedAt", "expectedPath", "correction", "comment"]
        if previous { keys.insert("expectedReview") }
        XCTAssertEqual(Set(edit.keys), keys)
        XCTAssertEqual(edit["expectedAt"] as? Double, 100)
        XCTAssertEqual(edit["expectedPath"] as? String, "/api/attachments/original.wav")
        XCTAssertEqual(edit["correction"] as? String, "After")
        XCTAssertEqual(edit["comment"] as? String, "")
        if previous {
            let actualReview = edit["expectedReview"] as? [String: Any]
            XCTAssertEqual(actualReview?.count, 3)
            XCTAssertEqual(actualReview?["correction"] as? String, "Before")
            XCTAssertEqual(actualReview?["comment"] as? String, "Note")
            XCTAssertEqual(actualReview?["updatedAt"] as? Double, 101)
        }
    }

    private func assertLegacyBody() {
        guard let body = requestJSON() else {
            XCTFail("Missing legacy body")
            return
        }
        XCTAssertEqual(Set(body.keys), ["correction", "comment"])
        XCTAssertEqual(body["correction"] as? String, "After")
        XCTAssertEqual(body["comment"] as? String, "")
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

    func testConditionalReviewSendsScopedPatchAndOmitsAbsentReview() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingReceiptProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        for (host, message) in [("scoped-present", savedVoice()), ("scoped-absent", unreviewedVoice())] {
            let origin = try XCTUnwrap(Connection.parse("https://\(host).example"))
            let client = CompanionClient(connection: origin, token: "fixture", session: session)
            var draft = try XCTUnwrap(PhoneRecordingDraft(threadID: "phone", message: message))
            draft.correction = "After"
            draft.comment = ""
            let receipt = try await client.reviewRecording(draft, conditional: true)
            XCTAssertEqual(receipt.recordingReview?.correction, "After")
            XCTAssertEqual(receipt.recordingReview?.comment, "")
        }
    }

    func testConditionalReviewDoesNotDowngradeAfterConflictOrUncertainReceipt() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingReceiptProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        for host in ["scoped-conflict", "scoped-uncertain"] {
            let origin = try XCTUnwrap(Connection.parse("https://\(host).example"))
            let client = CompanionClient(connection: origin, token: "fixture", session: session)
            var draft = try XCTUnwrap(PhoneRecordingDraft(threadID: "phone", message: savedVoice()))
            draft.correction = "After"
            draft.comment = ""
            do {
                _ = try await client.reviewRecording(draft, conditional: true)
                XCTFail("An unconfirmed conditional review must fail")
            } catch {
                XCTAssertNotNil(error)
            }
        }
    }

    func testLegacyReviewUsesExactBodyWhenConditionalReviewIsDisabled() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecordingReceiptProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let origin = try XCTUnwrap(Connection.parse("https://legacy.example"))
        let client = CompanionClient(connection: origin, token: "fixture", session: session)
        var draft = try XCTUnwrap(PhoneRecordingDraft(threadID: "phone", message: savedVoice()))
        draft.correction = "After"
        draft.comment = ""
        let receipt = try await client.reviewRecording(draft, conditional: false)
        XCTAssertEqual(receipt.recordingReview?.correction, "After")
    }

    func testFleetDecodesScopedRecordingReviewAdvertisementAsOptIn() throws {
        let advertised = try JSONDecoder().decode(Fleet.self, from: Data(#"{"supportsScopedRecordingReview":true}"#.utf8))
        let legacy = try JSONDecoder().decode(Fleet.self, from: Data(#"{"bots":[],"groups":[]}"#.utf8))
        XCTAssertTrue(advertised.supportsScopedRecordingReview)
        XCTAssertFalse(legacy.supportsScopedRecordingReview)
        XCTAssertFalse(legacy.recordingReviewCapabilityMalformed)
        XCTAssertFalse(advertised.recordingReviewCapabilityMalformed)
    }

    func testMalformedReviewCapabilityPreservesRoomsWithoutAuthorizingLegacyEdits() throws {
        for value in [#""true""#, "1", "null", "[]", "{}"] {
            let payload = """
            {"supportsScopedRecordingReview":\(value),"supportsDirectConversationSend":true,
             "groups":[{"id":"one","threadId":"room-one","name":"Travel","memberIds":["a"],
                        "defaultResponder":{"kind":"mentions"},"bulletin":"","unread":false,"createdAt":7}]}
            """
            let roster = try JSONDecoder().decode(Fleet.self, from: Data(payload.utf8))
            XCTAssertEqual(roster.groups.map(\.id), ["one"])
            XCTAssertTrue(roster.supportsDirectConversationSend)
            XCTAssertFalse(roster.supportsScopedRecordingReview)
            XCTAssertTrue(roster.recordingReviewCapabilityMalformed)
        }
    }
}
