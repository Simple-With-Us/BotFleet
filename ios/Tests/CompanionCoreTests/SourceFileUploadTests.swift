import Foundation
import Testing
@testable import CompanionCore

private struct SourceUploadReply {
    let status: Int
    let data: Data
    var responsePath: String? = nil
    var redirectPath: String? = nil
}

private final class SourceUploadProtocol: URLProtocol, @unchecked Sendable {
    struct Capture {
        let url: URL
        let method: String?
        let headers: [String: String]
        let body: Data?
    }

    private struct Fixture {
        let reply: SourceUploadReply
        var requests: [Capture] = []
    }

    private static let lock = NSLock()
    private static var fixtures: [String: Fixture] = [:]

    static func register(_ reply: SourceUploadReply, host: String) {
        lock.withLock { fixtures[host] = Fixture(reply: reply) }
    }

    static func unregister(host: String) {
        lock.withLock { fixtures[host] = nil }
    }

    static func requests(to host: String) -> [Capture] {
        lock.withLock { fixtures[host]?.requests ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let capture = Capture(
            url: url, method: request.httpMethod, headers: request.allHTTPHeaderFields ?? [:], body: readBody()
        )
        let reply = Self.lock.withLock {
            Self.fixtures[host]?.requests.append(capture)
            return Self.fixtures[host]?.reply
        }
        guard let reply else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        var headers = ["Content-Type": "application/json"]
        let redirect = reply.redirectPath
            .flatMap { URL(string: $0, relativeTo: url)?.absoluteURL }
            .flatMap { $0 == url ? nil : $0 }
        if let redirect { headers["Location"] = redirect.absoluteString }
        let response = HTTPURLResponse(
            url: reply.responsePath.flatMap { URL(string: $0, relativeTo: url)?.absoluteURL } ?? url,
            statusCode: redirect != nil ? 302 : reply.status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        if let redirect {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirect), redirectResponse: response)
        } else {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.data)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func readBody() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

struct SourceFileUploadTests {
    private let generatedName = "8e688196-da3a-449e-87c7-f783d8ee7fb7.txt"
    private var generatedPath: String { "/fixture/BotFleet/attachments/\(generatedName)" }

    @Test func uploadsSourceAsPlainTextWithoutTheOriginalName() async throws {
        let samples = [
            ("Private.swift", "application/octet-stream", "let name = \"café\"\r\n"),
            ("thing.ts", "image/png", "export const value = 42;\n"),
            ("page.xml", "application/xml", "<?xml version=\"1.0\"?><page/>\n"),
        ]
        for (filename, mime, source) in samples {
            let bytes = Data(source.utf8)
            let reply = try receipt(byteCount: bytes.count)
            try await withFixture(reply) { client, host in
                let saved = try await client.uploadChatAttachment(data: bytes, mime: mime, filename: filename)
                #expect(saved.path == generatedPath)
                #expect(saved.mime == "text/plain")
                #expect(saved.bytes == bytes.count)
                let prompt = ChatAttachments.composeMessage(
                    text: "Read this", attachments: [.init(kind: .file, path: saved.path)]
                )
                let file = try #require(DocumentFeedbackAttachment.referenced(in: prompt).first)
                #expect(file.fetchPath == "/api/attachments/\(generatedName)")
                #expect(file.acceptsContentType(saved.mime))
                #expect(!prompt.contains(filename))

                let requests = SourceUploadProtocol.requests(to: host)
                #expect(requests.count == 1)
                let request = try #require(requests.first)
                #expect(request.url == URL(string: "http://\(host):8810/api/attachments"))
                #expect(request.method == "POST")
                #expect(request.headers.first { $0.key.lowercased() == "content-type" }?.value == "text/plain")
                #expect(!request.headers.keys.contains { $0.lowercased() == "x-file-name" })
                #expect(!request.headers.values.contains { $0.localizedCaseInsensitiveContains(filename) })
                #expect(request.body == bytes)
            }
        }
    }

    @Test func rejectsInvalidSourceReceipts() async throws {
        let bytes = Data("let value = 42\n".utf8)
        let markdownPath = generatedPath.replacingOccurrences(of: ".txt", with: ".md")
        let replies: [(String, SourceUploadReply)] = try [
            ("status 200", receipt(byteCount: bytes.count, status: 200)),
            ("different URL", receipt(byteCount: bytes.count, responsePath: "/api/other")),
            ("wrong byte count", receipt(byteCount: bytes.count + 1)),
            ("wrong MIME", receipt(byteCount: bytes.count, mime: "text/plain; charset=utf-8")),
            ("wrong suffix", receipt(byteCount: bytes.count, path: markdownPath)),
            ("unrecognized filename", receipt(byteCount: bytes.count, path: "/fixture/BotFleet/attachments/Private.txt")),
            ("wrong parent", receipt(byteCount: bytes.count, path: "/fixture/BotFleet/other/\(generatedName)")),
            ("redirect", receipt(byteCount: bytes.count, redirectPath: "/api/other")),
        ]
        for (reason, reply) in replies {
            await withFixture(reply) { client, host in
                await #expect(throws: APIError.self, "Expected the upload to refuse \(reason)") {
                    _ = try await client.uploadChatAttachment(data: bytes, mime: "text/plain", filename: "Private.swift")
                }
                #expect(SourceUploadProtocol.requests(to: host).map(\.url.path) == ["/api/attachments"])
            }
        }
    }

    private func receipt(
        byteCount: Int, status: Int = 201, mime: String = "text/plain", path: String? = nil,
        responsePath: String? = nil, redirectPath: String? = nil
    ) throws -> SourceUploadReply {
        let response = AttachmentResponse(path: path ?? generatedPath, mime: mime, bytes: byteCount)
        return SourceUploadReply(
            status: status, data: try JSONEncoder().encode(response),
            responsePath: responsePath, redirectPath: redirectPath
        )
    }

    private func withFixture(
        _ reply: SourceUploadReply, run: (CompanionClient, String) async throws -> Void
    ) async rethrows {
        let host = "source-\(UUID().uuidString.lowercased()).invalid"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [SourceUploadProtocol.self]
        let session = URLSession(configuration: configuration)
        SourceUploadProtocol.register(reply, host: host)
        defer {
            session.invalidateAndCancel()
            SourceUploadProtocol.unregister(host: host)
        }
        let client = CompanionClient(
            connection: Connection(name: "Source Upload Fixture", host: host, port: 8810),
            token: TestFixtures.fakeCompanionToken, session: session
        )
        try await run(client, host)
    }
}
