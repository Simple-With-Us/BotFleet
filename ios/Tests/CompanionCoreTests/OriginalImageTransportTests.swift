import Foundation
import XCTest
@testable import CompanionCore

private let originalFixturePath = "/Users/fixture/.botfleet/attachments/8d6ad85f-30e2-40ba-9aad-44ed00bd35a9.png"
private let originalFixtureBytes = Data([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a])

private final class OriginalImageRequestProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url else { XCTFail("Missing fixture URL"); return }
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(url.path, "/api/attachments/8d6ad85f-30e2-40ba-9aad-44ed00bd35a9.png")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture-token")
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertNil(url.query)

        var body = originalFixtureBytes
        var status = 200
        var headers = ["Content-Type": "image/png", "Content-Length": String(body.count)]
        var responseURL = url
        switch url.host {
        case "changed.example": responseURL = URL(string: "https://elsewhere.example/file.png")!
        case "partial.example":
            status = 206
            headers["Content-Range"] = "bytes 0-7/16"
        case "range.example": headers["Content-Range"] = "bytes 0-7/8"
        case "length.example": headers["Content-Length"] = String(body.count + 1)
        case "mime.example": headers["Content-Type"] = "text/html"
        case "signature.example": body = Data("not an image".utf8); headers["Content-Length"] = String(body.count)
        case "success.example": break
        default: XCTFail("Unexpected fixture host: \(url.host ?? "nil")")
        }

        guard let response = HTTPURLResponse(url: responseURL, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else {
            XCTFail("Could not create fixture response")
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class OriginalImageTransportTests: XCTestCase {
    private var session: URLSession!

    override func setUp() {
        super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OriginalImageRequestProtocol.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        super.tearDown()
    }

    private func image(origin: ConversationImage.Origin = .attachment(position: 0, path: originalFixturePath)) -> ConversationImage {
        ConversationImage(id: .init(messageID: "message_1", origin: origin))
    }

    private func client(host: String) -> CompanionClient {
        CompanionClient(connection: Connection(name: "Fixture", host: host, port: 8810), token: "fixture-token", session: session)
    }

    func testReturnsExactValidatedOriginalBytes() async throws {
        let bytes = try await client(host: "success.example").originalImage(for: image())
        XCTAssertEqual(bytes, originalFixtureBytes)
    }

    func testRejectsChangedResponseURL() async {
        await assertBadURL { try await self.client(host: "changed.example").originalImage(for: self.image()) }
    }

    func testRejectsPartialResponseAndContentRange() async {
        await assertBadURL { try await self.client(host: "partial.example").originalImage(for: self.image()) }
        await assertBadURL { try await self.client(host: "range.example").originalImage(for: self.image()) }
    }

    func testRejectsDeclaredLengthMismatch() async {
        do {
            _ = try await client(host: "length.example").originalImage(for: image())
            XCTFail("Expected a declared length mismatch to reject the response")
        } catch {
            // URLSession may surface a short stream as a transport error before
            // the client can compare the received and declared byte counts.
        }
    }

    func testRejectsUnsupportedMIMEAndWrongBodySignature() async {
        await assertBadURL { try await self.client(host: "mime.example").originalImage(for: self.image()) }
        await assertBadURL { try await self.client(host: "signature.example").originalImage(for: self.image()) }
    }

    func testRefusesScreenshotsAndNonAttachmentOriginsBeforeRequest() async {
        await assertBadURL { try await self.client(host: "success.example").originalImage(for: self.image(origin: .screenshot)) }
        await assertBadURL {
            try await self.client(host: "success.example").originalImage(for: self.image(origin: .attachment(position: 0, path: "/tmp/image.png")))
        }
    }

    private func assertBadURL(_ operation: () async throws -> Data, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await operation()
            XCTFail("Expected APIError.badURL", file: file, line: line)
        } catch APIError.badURL {
        } catch {
            XCTFail("Expected APIError.badURL, got \(error)", file: file, line: line)
        }
    }
}
