#if os(macOS)
import Foundation
import XCTest
@testable import CompanionCore

private final class LocalSkillFolderImportURLProtocol: URLProtocol {
    struct Capture {
        let method: String?
        let scheme: String?
        let host: String?
        let path: String
        let authorization: String?
        let body: Data?
    }

    static let lock = NSLock()
    static var responseBody = Data()
    static var statusCode = 201
    static var captures: [Capture] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.captures.append(Capture(
            method: request.httpMethod,
            scheme: request.url?.scheme,
            host: request.url?.host,
            path: request.url?.path ?? "",
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            body: Self.readBody(from: request)
        ))
        let statusCode = Self.statusCode
        let responseBody = Self.responseBody
        Self.lock.unlock()

        guard let url = request.url,
              let response = HTTPURLResponse(
                url: url,
                statusCode: statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: responseBody)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func reset(statusCode: Int = 201, responseBody: Data = Data()) {
        lock.lock()
        captures = []
        self.statusCode = statusCode
        self.responseBody = responseBody
        lock.unlock()
    }

    static func captured() -> [Capture] {
        lock.lock()
        defer { lock.unlock() }
        return captures
    }

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1_024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

final class LocalSkillFolderImportTests: XCTestCase {
    private let botId = "bot_1"
    private var temporaryFolder: URL!

    override func setUpWithError() throws {
        LocalSkillFolderImportURLProtocol.reset()
        temporaryFolder = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-skill-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryFolder, withIntermediateDirectories: true)
        try Data("---\nname: local-skill\ndescription: Synthetic fixture\n---\n".utf8)
            .write(to: temporaryFolder.appendingPathComponent("SKILL.md"))
    }

    override func tearDownWithError() throws {
        if let temporaryFolder {
            try? FileManager.default.removeItem(at: temporaryFolder)
        }
    }

    private func client(
        host: String = "127.0.0.1",
        scheme: String = "http",
        token: String? = nil
    ) throws -> CompanionClient {
        let kind: CompanionEndpointKind = scheme == "https" ? .hosted : .lan
        let endpoint = try XCTUnwrap(CompanionEndpoint(
            url: "\(scheme)://\(Connection.urlHost(host)):4748",
            kind: kind,
            priority: 0
        ))
        let connection = Connection(
            id: "local-skill-test",
            name: "Fixture",
            host: host,
            port: 4748,
            activeEndpoint: endpoint,
            allowedRouteKinds: [kind],
            allowedLocalRouteURLs: kind == .lan ? [endpoint.url] : []
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LocalSkillFolderImportURLProtocol.self]
        return CompanionClient(connection: connection, token: token, session: URLSession(configuration: configuration))
    }

    private func listingJSON(
        source: String? = nil,
        enabled: String = "false",
        name: String = "local-skill",
        warnings: String? = "[\"contains a synthetic warning\"]",
        skippedFiles: String? = "[\"run.sh\"]",
        importedAt: String = "\"2026-12-18T12:00:00.000Z\""
    ) -> String {
        let escapedSource = (source ?? temporaryFolder.path).replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let optionalFields = [
            warnings.map { "\"warnings\":\($0)" },
            skippedFiles.map { "\"skippedFiles\":\($0)" },
        ].compactMap { $0 }.joined(separator: ",")
        let optionalFieldsPrefix = optionalFields.isEmpty ? "" : ",\(optionalFields)"
        return """
        {"installed":[{"name":"\(name)","description":"Synthetic fixture","enabled":\(enabled),"source":"\(escapedSource)","importedAt":\(importedAt)\(optionalFieldsPrefix)}],"errors":[]}
        """
    }

    private func setResponse(_ body: String, status: Int = 201) {
        LocalSkillFolderImportURLProtocol.reset(statusCode: status, responseBody: Data(body.utf8))
    }

    private func assertImportRefused(
        by client: CompanionClient,
        folder: URL? = nil,
        botId: String? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            _ = try await client.importLocalSkillFolder(botId: botId ?? self.botId, folder: folder ?? temporaryFolder)
            XCTFail("Expected the local skill import to be refused", file: file, line: line)
        } catch {
            // Refusal is the contract; the specific transport presentation is not.
        }
    }

    func testImportCapabilityRequiresUnauthenticatedNumericLoopbackHTTP() throws {
        XCTAssertTrue(try client().canImportLocalSkillFolder)
        XCTAssertTrue(try client(host: "::1").canImportLocalSkillFolder)
        XCTAssertFalse(try client(host: "localhost").canImportLocalSkillFolder)
        XCTAssertFalse(try client(host: "127.evil.test").canImportLocalSkillFolder)
        XCTAssertFalse(try client(scheme: "https").canImportLocalSkillFolder)
        XCTAssertFalse(try client(token: TestFixtures.fakeCompanionToken).canImportLocalSkillFolder)
    }

    func testImportPostsSelectedAbsoluteFolderWithoutCredentialAndAcceptsExactDisabledReceipt() async throws {
        setResponse(listingJSON())

        let skill = try await client().importLocalSkillFolder(botId: botId, folder: temporaryFolder)

        XCTAssertEqual(skill.name, "local-skill")
        XCTAssertFalse(skill.enabled)
        XCTAssertEqual(skill.source, temporaryFolder.path)
        XCTAssertEqual(skill.importedAt, "2026-12-18T12:00:00.000Z")
        XCTAssertEqual(skill.warnings, ["contains a synthetic warning"])
        XCTAssertEqual(skill.skippedFiles, ["run.sh"])
        let request = try XCTUnwrap(LocalSkillFolderImportURLProtocol.captured().only)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.scheme, "http")
        XCTAssertEqual(request.host, "127.0.0.1")
        XCTAssertEqual(request.path, "/api/bots/\(botId)/skills")
        XCTAssertNil(request.authorization)
        let body = try XCTUnwrap(request.body)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["folder"])
        XCTAssertEqual(object["folder"] as? String, temporaryFolder.path)
    }

    func testRefusesNonLoopbackHostBeforeNetwork() async throws {
        try await assertImportRefused(by: client(host: "localhost"))
        try await assertImportRefused(by: client(host: "127.evil.test"))
        XCTAssertEqual(LocalSkillFolderImportURLProtocol.captured().count, 0)
    }

    func testRefusesLoopbackWithHTTPSOrAnyServerTokenBeforeNetwork() async throws {
        try await assertImportRefused(by: client(scheme: "https"))
        try await assertImportRefused(by: client(token: TestFixtures.fakeCompanionToken))
        XCTAssertEqual(LocalSkillFolderImportURLProtocol.captured().count, 0)
    }

    func testRefusesUnsafeBotIdsBeforeNetwork() async throws {
        try await assertImportRefused(by: client(), botId: "")
        try await assertImportRefused(by: client(), botId: "../other")
        try await assertImportRefused(by: client(), botId: "bot/other")
        XCTAssertEqual(LocalSkillFolderImportURLProtocol.captured().count, 0)
    }

    func testRefusesFolderURLsThatAreNotAbsoluteLocalFileURLsBeforeNetwork() async throws {
        let remoteFolder = try XCTUnwrap(URL(string: "file://example.test/tmp/skill"))
        let nonFileFolder = try XCTUnwrap(URL(string: "https://127.0.0.1/tmp/skill"))
        try await assertImportRefused(by: client(), folder: nonFileFolder)
        try await assertImportRefused(by: client(), folder: remoteFolder)
        var queried = try XCTUnwrap(URLComponents(url: temporaryFolder, resolvingAgainstBaseURL: false))
        queried.queryItems = [URLQueryItem(name: "source", value: "elsewhere")]
        try await assertImportRefused(by: client(), folder: try XCTUnwrap(queried.url))
        XCTAssertEqual(LocalSkillFolderImportURLProtocol.captured().count, 0)
    }

    func testRefusesMissingFolderBeforeNetwork() async throws {
        let missing = temporaryFolder.appendingPathComponent("missing", isDirectory: true)
        try await assertImportRefused(by: client(), folder: missing)
        XCTAssertEqual(LocalSkillFolderImportURLProtocol.captured().count, 0)
    }

    func testRequires201EvenWhenTheReceiptLooksValid() async throws {
        setResponse(listingJSON(), status: 200)
        try await assertImportRefused(by: client())
        XCTAssertEqual(LocalSkillFolderImportURLProtocol.captured().count, 1)
    }

    func testRejectsEnabledMalformedAndMissingEnabledReceipts() async throws {
        for enabled in ["true", "\"false\""] {
            setResponse(listingJSON(enabled: enabled))
            try await assertImportRefused(by: client())
        }
        var missingEnabled = listingJSON()
        missingEnabled = missingEnabled.replacingOccurrences(of: "\"enabled\":false,", with: "")
        setResponse(missingEnabled)
        try await assertImportRefused(by: client())
    }

    func testRejectsWrongSourceInvalidListingAndMissingServerArrays() async throws {
        setResponse(listingJSON(source: temporaryFolder.path + "/different"))
        try await assertImportRefused(by: client())

        setResponse(listingJSON(name: ""))
        try await assertImportRefused(by: client())

        setResponse(listingJSON(warnings: "null"))
        try await assertImportRefused(by: client())

        setResponse(listingJSON(skippedFiles: "\"run.sh\""))
        try await assertImportRefused(by: client())

        setResponse(listingJSON(warnings: nil))
        try await assertImportRefused(by: client())

        setResponse(listingJSON(skippedFiles: nil))
        try await assertImportRefused(by: client())

        setResponse(listingJSON(importedAt: "null"))
        try await assertImportRefused(by: client())
    }

    func testRejectsEmptyPartialDuplicateAndMalformedResultEnvelopes() async throws {
        setResponse(#"{"installed":[],"errors":[]}"#)
        try await assertImportRefused(by: client())

        setResponse("""
        {"installed":[{"name":"local-skill","description":"Synthetic fixture","enabled":false,"source":"\(temporaryFolder.path)","importedAt":"2026-12-18T12:00:00.000Z","warnings":[],"skippedFiles":[]}],"errors":["partial"]}
        """)
        try await assertImportRefused(by: client())

        let listing = listingJSON()
        let rowStart = try XCTUnwrap(listing.range(of: "{\"name\"")).lowerBound
        let rowEnd = try XCTUnwrap(listing.range(of: "}],\"errors\"")).lowerBound
        let row = String(listing[rowStart...rowEnd])
        let duplicated = listing.replacingOccurrences(of: row, with: "\(row),\(row)")
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(duplicated.utf8)) as? [String: Any])
        XCTAssertEqual((parsed["installed"] as? [[String: Any]])?.count, 2)
        setResponse(duplicated)
        try await assertImportRefused(by: client())

        setResponse(#"{"installed":[{"name":"local-skill","enabled":false}],"errors":[]}"#)
        try await assertImportRefused(by: client())

        setResponse(#"{"installed":[{"name":"local-skill","enabled":false}],"errors":null}"#)
        try await assertImportRefused(by: client())
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
#endif
