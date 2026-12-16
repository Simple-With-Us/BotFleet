import Foundation
import XCTest
@testable import CompanionCore

private let fixtureName = "8d6ad85f-30e2-40ba-9aad-44ed00bd35a9.pdf"
private let fixturePDF = Data([37, 80, 68, 70, 45, 49, 46, 55, 10, 0, 0xff, 10])
private let fixturePath = "/fixture/attachments/\(fixtureName)"

private final class FileRequestProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(url.path, "/api/threads/thread-1/messages/message_2/attachments/\(fixtureName)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(url.query)
        var headers = ["Content-Type": "application/pdf", "Content-Length": String(fixturePDF.count)]
        var status = 200
        var responseURL = url
        switch url.host {
        case "success.example": break
        case "mismatch.example": headers["Content-Type"] = "text/html"
        case "error.example": status = 404
        case "partial.example": status = 206
        case "long.example": headers["Content-Length"] = String(fixturePDF.count - 1)
        case "short.example": headers["Content-Length"] = String(fixturePDF.count + 1)
        case "limit.example": headers["Content-Length"] = String(ChatAttachments.fileMaxBytes + 1)
        case "changed.example": responseURL = URL(string: "https://different.example/file")!
        default: XCTFail("Unrecognized fixture host")
        }
        let http = HTTPURLResponse(url: responseURL, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: fixturePDF)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class ConversationAttachmentTests: XCTestCase {
    private func row(path: String = fixturePath) -> Message {
        var row = Message(id: "message_2", role: .bot, kind: .text, at: 1)
        row.text = ChatAttachments.composeMessage(text: "Here it is.", attachments: [.init(kind: .file, path: path)])
        return row
    }

    private func file(_ message: Message, path: String = fixturePath) -> ConversationAttachment? {
        ConversationAttachment(threadID: "thread-1", message: message, path: path)
    }

    func testSavingDuringBranchChangeRequiresTheActivePrimaryLineage() throws {
        let original = row()
        let attachment = try XCTUnwrap(file(original))
        var state = CompanionState()
        var child = Message(id: "child", role: .user, kind: .text, at: 2)
        child.parentId = original.id
        let sibling = Message(id: "sibling", role: .bot, kind: .text, at: 3)
        state.messages[attachment.threadID] = [original, child, sibling]
        XCTAssertTrue(attachment.isCurrent(in: state, scope: .primary(activeLeafID: child.id)))
        for leaf in [nil, "", "missing", sibling.id] {
            XCTAssertFalse(attachment.isCurrent(in: state, scope: .primary(activeLeafID: leaf)))
        }
        XCTAssertTrue(attachment.isCurrent(in: state, scope: .roomOrRetained))
        state.messages[attachment.threadID]?.append(child)
        XCTAssertFalse(attachment.isCurrent(in: state, scope: .primary(activeLeafID: child.id)))
        state.hydrate(Fleet(bots: [], groups: [], usesChronologicalTranscript: true))
        state.messages[attachment.threadID] = [original, child]
        XCTAssertTrue(attachment.isCurrent(in: state, scope: .primary(activeLeafID: nil)))
    }

    func testAnAmbiguousIntermediateParentCannotAuthorizeTheDownload() throws {
        let original = row()
        let attachment = try XCTUnwrap(file(original))
        var middle = Message(id: "K", role: .user, kind: .text, at: 2)
        middle.parentId = original.id
        var child = Message(id: "child", role: .bot, kind: .text, at: 3)
        child.parentId = middle.id
        var state = CompanionState()
        state.messages[attachment.threadID] = [original, middle, middle, child]
        XCTAssertFalse(attachment.isCurrent(in: state, scope: .primary(activeLeafID: child.id)))
        middle.id = "\u{212A}"
        state.messages[attachment.threadID] = [original, middle, child]
        XCTAssertFalse(attachment.isCurrent(in: state, scope: .primary(activeLeafID: child.id)))
    }

    func testBoundToTheOriginalRowAndReference() throws {
        let original = row()
        let marker = try XCTUnwrap(file(original))
        XCTAssertEqual(marker.filename, fixtureName)
        XCTAssertEqual(marker.contentType, "application/pdf")
        XCTAssertTrue(marker.isCurrent(in: [original]))
        XCTAssertFalse(marker.isCurrent(in: [original, original]))
        XCTAssertFalse(marker.isCurrent(in: [row(path: "/another/attachments/\(fixtureName)")]))
        var changed = original
        changed.id = "different"
        XCTAssertFalse(marker.isReferenced(in: changed))
        changed = original
        changed.role = .user
        XCTAssertFalse(marker.isReferenced(in: changed))
        XCTAssertNotNil(file(changed))
        changed.queued = true
        XCTAssertNil(file(changed))
        XCTAssertNil(ConversationAttachment(threadID: "../another", message: original, path: fixturePath))
    }

    func testAcceptsOnlyCompleteStandaloneGroupsOfFileMarkers() {
        let other = "/fixture/attachments/2860b073-b82e-4e77-b544-4c5327155ac0.txt"
        let files = [fixturePath, other].map { ChatAttachments.composeMessage(text: "", attachments: [.init(kind: .file, path: $0)]) }
        let block = files.joined(separator: "\r\n")
        var message = row()
        for body in [block, "Here are both.\n\n\(block)\n\nDone."] {
            message.text = body
            XCTAssertNotNil(file(message))
            XCTAssertNotNil(file(message, path: other))
        }
        for suffix in ["/>", ">", " \t/>\t"] {
            message.text = "<attached-file path=\"\(fixturePath)\"\(suffix)"
            XCTAssertNotNil(file(message))
        }
        for body in ["Example\n\(block)", "\(block)\ncontinued", "~~~\n\n\(block)\n\n~~~",
                     "<!-- --> <!--\n\n\(block)\n\n-->"] {
            message.text = body
            XCTAssertNil(file(message))
            XCTAssertNil(file(message, path: other))
        }
    }

    func testRejectsProseCodeImagesAndNoncanonicalNames() throws {
        let tag = ChatAttachments.composeMessage(text: "", attachments: [.init(kind: .file, path: fixturePath)])
        for body in ["Example \(tag)", "~~~\n\n\(tag)\n\n~~~", "<!--\n\n\(tag)\n\n-->",
                     "\(tag)\n\n\(tag)", "    \(tag)", fixturePath, tag.replacingOccurrences(of: "-file", with: "-image")] {
            var message = row()
            message.text = body
            XCTAssertNil(file(message))
        }
        for path in ["/tmp/\(fixtureName)", "/fixture/../attachments/\(fixtureName)",
                     "https://example.com/attachments/\(fixtureName)", "\(fixturePath)?download",
                     "/fixture/attachments/a.pdf", fixturePath.uppercased(),
                     String(fixturePath.dropLast(3)) + "svg", String(fixturePath.dropLast(3)) + "bin"] {
            XCTAssertNil(file(row(path: path), path: path))
        }
        XCTAssertEqual(ConversationAttachment.mime(for: String(fixtureName.dropLast(3)) + "m4a"), "audio/mp4")
        XCTAssertEqual(ConversationAttachment.mime(for: String(fixtureName.dropLast(3)) + "json"), "application/json")
    }

    func testScopedDownloadRejectsChangedOriginTypeLengthAndPartialResults() async throws {
        let file = try XCTUnwrap(file(row()))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FileRequestProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        func client(_ host: String) throws -> CompanionClient {
            let connection = try XCTUnwrap(Connection.parse("https://\(host).example"))
            return CompanionClient(connection: connection, token: "fixture", session: session)
        }
        let data = try await client("success").conversationAttachment(file)
        XCTAssertEqual(data, fixturePDF)
        for host in ["mismatch", "error", "partial", "long", "short", "limit", "changed"] {
            do {
                _ = try await client(host).conversationAttachment(file)
                XCTFail("Accepted invalid download from \(host)")
            } catch { }
        }
    }
}
