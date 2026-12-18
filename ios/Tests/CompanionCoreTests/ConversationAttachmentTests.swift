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

    @MainActor
    func testPDFPreviewLoadsOnlyTheAuthorizedBranchAndDropsAChangedTarget() async throws {
        let original = row()
        let attachment = try XCTUnwrap(file(original))
        let sibling = Message(id: "sibling", role: .bot, kind: .text, at: 2)
        var state = CompanionState()
        state.messages[attachment.threadID] = [original, sibling]
        var leaf = sibling.id
        var loads = 0
        func current() -> Bool { attachment.isCurrent(in: state, scope: .primary(activeLeafID: leaf)) }

        do {
            _ = try await MacPDFPreviewFile.prepare(attachment, isCurrent: current) {
                loads += 1
                return fixturePDF
            }
            XCTFail("An inactive reply must not load")
        } catch ConversationAttachmentError.unavailable {}
        XCTAssertEqual(loads, 0)

        leaf = original.id
        do {
            _ = try await MacPDFPreviewFile.prepare(attachment, isCurrent: current) {
                loads += 1
                await Task.yield()
                leaf = sibling.id
                return fixturePDF
            }
            XCTFail("A PDF from the previous branch must not open")
        } catch ConversationAttachmentError.unavailable {}
        XCTAssertEqual(loads, 1)

        leaf = original.id
        var matchingHost = true
        do {
            _ = try await MacPDFPreviewFile.prepare(attachment, isCurrent: { matchingHost && current() }) {
                await Task.yield()
                matchingHost = false
                return fixturePDF
            }
            XCTFail("A PDF from the previous host must not open")
        } catch ConversationAttachmentError.unavailable {}
    }

    func testPDFPreviewUsesAPrivateFileAndDeletesItWhenReleased() throws {
        let root = try makePreviewRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let attachment = try XCTUnwrap(file(row()))
        var preview: MacPDFPreviewFile? = try MacPDFPreviewFile.stage(attachment, bytes: fixturePDF, in: root)
        let url = try XCTUnwrap(preview?.previewURL)
        XCTAssertEqual(url.lastPathComponent, "Preview.pdf")
        XCTAssertEqual(try Data(contentsOf: url), fixturePDF)
        let directory = url.deletingLastPathComponent()
        let directoryMode = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int)
        let fileMode = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
        XCTAssertEqual(directoryMode & 0o777, 0o700)
        XCTAssertEqual(fileMode & 0o777, 0o600)
        preview = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testPDFPreviewRefusesTypeMagicSizeAndLinkedRoots() throws {
        let root = try makePreviewRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let attachment = try XCTUnwrap(file(row()))
        let textPath = String(fixturePath.dropLast(3)) + "txt"
        let text = try XCTUnwrap(file(row(path: textPath), path: textPath))
        XCTAssertThrowsError(try MacPDFPreviewFile.stage(text, bytes: fixturePDF, in: root))
        XCTAssertThrowsError(try MacPDFPreviewFile.stage(attachment, bytes: Data("<html>".utf8), in: root))
        XCTAssertThrowsError(try MacPDFPreviewFile.stage(attachment, bytes: Data("%PDF-".utf8), in: root))
        let oversized = fixturePDF + Data(count: ChatAttachments.fileMaxBytes)
        XCTAssertThrowsError(try MacPDFPreviewFile.stage(attachment, bytes: oversized, in: root))

        let alias = root.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        XCTAssertThrowsError(try MacPDFPreviewFile.stage(attachment, bytes: fixturePDF, in: alias))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["alias"])
    }

    func testPDFPreviewRejectsAndPreservesAReplacementLink() throws {
        let root = try makePreviewRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("outside.pdf")
        try fixturePDF.write(to: outside)
        let attachment = try XCTUnwrap(file(row()))
        var preview: MacPDFPreviewFile? = try MacPDFPreviewFile.stage(attachment, bytes: fixturePDF, in: root)
        let url = try XCTUnwrap(preview?.previewURL)
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: outside)
        XCTAssertNil(preview?.previewURL)
        preview = nil
        XCTAssertEqual(try Data(contentsOf: outside), fixturePDF)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: url.path), outside.path)
    }

    func testPDFPreviewRefusesAnExtraLinkBeforeWritingAnyBytes() throws {
        let root = try makePreviewRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let extraLink = root.appendingPathComponent("extra.pdf")
        let attachment = try XCTUnwrap(file(row()))

        XCTAssertThrowsError(try MacPDFPreviewFile.stage(attachment, bytes: fixturePDF, in: root) { url in
            try FileManager.default.linkItem(at: url, to: extraLink)
        }) { error in
            XCTAssertTrue(error is ConversationAttachmentError, "Expected the file identity check to refuse the hard link, got \(error)")
        }
        XCTAssertEqual(try Data(contentsOf: extraLink), Data())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["extra.pdf"])
    }

    func testPDFPreviewRefusesAReplacedNameBeforeWritingAnyBytes() throws {
        let root = try makePreviewRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("original.pdf")
        let attachment = try XCTUnwrap(file(row()))
        let replacement = Data("replacement".utf8)
        var replacedURL: URL?

        XCTAssertThrowsError(try MacPDFPreviewFile.stage(attachment, bytes: fixturePDF, in: root) { url in
            try FileManager.default.moveItem(at: url, to: original)
            try replacement.write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            replacedURL = url
        }) { error in
            XCTAssertTrue(error is ConversationAttachmentError, "Expected the file identity check to refuse the replacement, got \(error)")
        }
        XCTAssertEqual(try Data(contentsOf: original), Data())
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(replacedURL)), replacement)
    }

    func testPDFPreviewCleanupPreservesAReplacementWithTheSameModeAndSize() throws {
        let root = try makePreviewRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let attachment = try XCTUnwrap(file(row()))
        var preview: MacPDFPreviewFile? = try MacPDFPreviewFile.stage(attachment, bytes: fixturePDF, in: root)
        let url = try XCTUnwrap(preview?.previewURL)
        try FileManager.default.removeItem(at: url)
        var replacement = fixturePDF
        replacement[replacement.count - 1] = 32
        try replacement.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        XCTAssertNil(preview?.previewURL)
        preview = nil
        XCTAssertEqual(try Data(contentsOf: url), replacement)
    }

    func testPDFPreviewCleanupDoesNotFollowAReplacedDirectory() throws {
        let root = try makePreviewRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let outsideFile = outside.appendingPathComponent("Preview.pdf")
        try fixturePDF.write(to: outsideFile)
        let attachment = try XCTUnwrap(file(row()))
        var preview: MacPDFPreviewFile? = try MacPDFPreviewFile.stage(attachment, bytes: fixturePDF, in: root)
        let directory = try XCTUnwrap(preview?.previewURL).deletingLastPathComponent()
        let movedDirectory = root.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.moveItem(at: directory, to: movedDirectory)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: outside)
        XCTAssertNil(preview?.previewURL)
        preview = nil
        XCTAssertEqual(try Data(contentsOf: outsideFile), fixturePDF)
        XCTAssertFalse(FileManager.default.fileExists(atPath: movedDirectory.appendingPathComponent("Preview.pdf").path))
    }

    private func makePreviewRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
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
