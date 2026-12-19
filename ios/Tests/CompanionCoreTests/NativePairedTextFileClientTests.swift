import Foundation
import Testing
@testable import CompanionCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@Suite(.serialized)
struct NativePairedTextFileClientTests {
    private let fileData = Data("α\r\n".utf8)
    private let receiptJSON = #"{"ok":true,"threadId":"thread-1","messageId":"request-1","textFileBytes":4}"#

    @Test func validatesTextBytesAndSelection() {
        let atLimit = Data(repeating: 65, count: NativePairedTextFile.maxBytes)
        #expect(NativePairedTextFile(data: atLimit)?.data == atLimit)
        #expect(NativePairedTextFile(data: Data(repeating: 65, count: atLimit.count + 1)) == nil)
        for data in [Data(), Data([0xC0, 0xAF]), Data([65, 0, 66]), Data([65, 127])] {
            #expect(NativePairedTextFile(data: data) == nil)
        }

        for (name, mime) in [
            ("Notes.TXT", "text/plain; charset=UTF-8"),
            ("Feature.swift", "application/octet-stream"),
            ("fixture.XML", "application/xml"),
            ("worker.ts", "text/plain"),
        ] {
            let selection = PendingChatAttachment(name: name, mime: mime, data: fileData)
            #expect(NativePairedTextFile(selection: selection)?.data == fileData)
        }
        for (name, mime) in [
            ("Notes.txt", "image/png"),
            ("worker.ts", "image/svg+xml"),
            ("Notes.txt", "application/pdf"),
            ("Report.pdf", "text/plain"),
            ("archive.zip", "application/octet-stream"),
            ("../Notes.txt", "text/plain"),
            ("folder/worker.ts", "text/plain"),
            ("line\u{85}break.txt", "text/plain"),
            ("line\u{2028}break.txt", "text/plain"),
            ("line\u{2029}break.swift", "application/octet-stream"),
        ] {
            let selection = PendingChatAttachment(name: name, mime: mime, data: fileData)
            #expect(NativePairedTextFile(selection: selection) == nil)
        }
    }

    @Test func rejectsSymlinkedAncestorsEvenWhenTheLeafItselfIsRegular() throws {
        let files = FileManager.default
        let directory = try fixtureDirectory()
        defer { try? files.removeItem(at: directory) }
        let child = directory.appendingPathComponent("child", isDirectory: true)
        let alias = directory.appendingPathComponent("redirect", isDirectory: true)
        try files.createDirectory(at: child, withIntermediateDirectories: false)
        try fileData.write(to: child.appendingPathComponent("notes.txt"))
        try files.createSymbolicLink(at: alias, withDestinationURL: child)
        #expect(throws: CocoaError.self) {
            _ = try NativePairedTextFile.readSelectedFile(at: alias.appendingPathComponent("notes.txt"))
        }
        let selected = child.appendingPathComponent("notes.txt")
        let moved = directory.appendingPathComponent("moved", isDirectory: true)
        #expect(throws: CocoaError.self) {
            _ = try NativePairedTextFile.readSelectedFile(at: selected) {
                try files.moveItem(at: child, to: moved)
                try files.createSymbolicLink(at: child, withDestinationURL: moved)
            }
        }
        #expect(try Data(contentsOf: selected) == fileData)
    }

    @Test func leavesSpaceForTheHostMarkerBeforeMakingARequest() async throws {
        let (client, session) = buildClient()
        defer { session.invalidateAndCancel() }
        PairedTextFileProtocol.reset(.response(receiptJSON))
        let file = try #require(NativePairedTextFile(data: fileData))
        let caption = String(repeating: "a", count: NativePairedTextFile.maxCaptionBytes - 2) + "é"
        let marker = ChatAttachments.composeMessage(
            text: caption, attachments: [.init(kind: .file, path: String(repeating: "\"", count: 1024))]
        )
        #expect(marker.utf8.count <= CompanionFieldLimits.messageContent)
        let error = await #expect(throws: NativePairedTextFileInputError.self) {
            _ = try await client.sendNativeTextFile(
                file, text: caption + "a", toBot: "bot_1", threadId: "thread-1", idempotencyKey: "request-1"
            )
        }
        guard case .promptTooLong? = error else {
            Issue.record("Expected a local caption limit error.")
            return
        }
        #expect(PairedTextFileProtocol.captured().isEmpty)
        _ = try await client.sendNativeTextFile(
            file, text: caption, toBot: "bot_1", threadId: "thread-1", idempotencyKey: "request-1"
        )
        #expect(PairedTextFileProtocol.captured().count == 1)
    }

    @Test func readsRegularFilesUpToTheLimit() throws {
        let directory = try fixtureDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes.txt")
        try fileData.write(to: file)
        #expect(try NativePairedTextFile.readSelectedFile(at: file) == fileData)

        let atLimit = Data(repeating: 65, count: NativePairedTextFile.maxBytes)
        try atLimit.write(to: file)
        #expect(try NativePairedTextFile.readSelectedFile(at: file) == atLimit)

        try (atLimit + Data([65])).write(to: file)
        let rejection = #expect(throws: CocoaError.self) {
            _ = try NativePairedTextFile.readSelectedFile(at: file)
        }
        #expect(rejection?.code == .fileReadTooLarge)
    }

    @Test func refusesLinksAndSpecialFiles() throws {
        let files = FileManager.default
        let directory = try fixtureDirectory()
        defer { try? files.removeItem(at: directory) }
        let file = directory.appendingPathComponent("notes.txt")
        let symlink = directory.appendingPathComponent("symlink.txt")
        let hardLink = directory.appendingPathComponent("hardlink.txt")
        let fifo = directory.appendingPathComponent("fifo.txt")
        try fileData.write(to: file)
        try files.createSymbolicLink(at: symlink, withDestinationURL: file)
        let symlinkRejection = #expect(throws: CocoaError.self) {
            _ = try NativePairedTextFile.readSelectedFile(at: symlink)
        }
        #expect(symlinkRejection?.code == .fileReadUnknown)

        try files.linkItem(at: file, to: hardLink)
        try #require(mkfifo(fifo.path, 0o600) == 0)
        for candidate in [file, hardLink, fifo, directory] {
            let rejection = #expect(throws: CocoaError.self) {
                _ = try NativePairedTextFile.readSelectedFile(at: candidate)
            }
            #expect(rejection?.code == .fileReadUnknown)
        }
    }

    @Test func refusesAChangedSelectionAfterReading() throws {
        let files = FileManager.default
        let directory = try fixtureDirectory()
        defer { try? files.removeItem(at: directory) }
        let selected = directory.appendingPathComponent("selected", isDirectory: true)
        let moved = directory.appendingPathComponent("moved", isDirectory: true)
        let file = selected.appendingPathComponent("notes.txt")
        let replacementData = Data(repeating: 65, count: fileData.count)
        try files.createDirectory(at: selected, withIntermediateDirectories: false)
        try fileData.write(to: file)

        let rejection = #expect(throws: CocoaError.self) {
            _ = try NativePairedTextFile.readSelectedFile(at: file) {
                try files.moveItem(at: selected, to: moved)
                try files.createDirectory(at: selected, withIntermediateDirectories: false)
                try replacementData.write(to: file)
            }
        }
        #expect(rejection?.code == .fileReadUnknown)
        #expect(try Data(contentsOf: file) == replacementData)
    }

    @Test func readsOptInFromTheRosterAndDefaultsToFalse() async throws {
        let (client, session) = buildClient()
        defer { session.invalidateAndCancel() }
        for advertised in [false, true] {
            let body = advertised ? #"{"supportsNativeTextFileSend":true}"# : "{}"
            PairedTextFileProtocol.reset(.response(body))
            let fleet = try await client.fleet(messages: 0)
            let capabilities = try await client.chatCapabilities()
            #expect(fleet.supportsNativeTextFileSend == advertised)
            #expect(capabilities.supportsNativeTextFileSend == advertised)
        }
    }

    @Test func postsOnlyThePromptIDsAndBytes() async throws {
        let (client, session) = buildClient()
        defer { session.invalidateAndCancel() }
        let file = try #require(NativePairedTextFile(data: fileData))
        PairedTextFileProtocol.reset(.response(receiptJSON))

        let receipt = try await client.sendNativeTextFile(
            file, text: "Check this file.", toBot: "bot_1", threadId: "thread-1", idempotencyKey: "request-1"
        )
        #expect(receipt.messageId == "request-1")
        #expect(receipt.textFileBytes == fileData.count)
        let captured = PairedTextFileProtocol.captured()
        #expect(captured.count == 1)
        let request = try #require(captured.first)
        #expect(request.url?.absoluteString == "http://127.0.0.1:8810/api/bots/bot_1/send-text-file")
        #expect(request.method == "POST")
        #expect(request.authorization == "Bearer fixture-only")
        #expect(request.contentType == "application/json")
        let json = try #require(JSONSerialization.jsonObject(with: request.body) as? [String: String])
        #expect(json == [
            "text": "Check this file.", "threadId": "thread-1", "idempotencyKey": "request-1",
            "textFileBase64": fileData.base64EncodedString(),
        ])
    }

    @Test func refusesInvalidInputsBeforeContactingTheHost() async throws {
        let (client, session) = buildClient()
        defer { session.invalidateAndCancel() }
        PairedTextFileProtocol.reset(.response(receiptJSON))
        let file = try #require(NativePairedTextFile(data: fileData))
        for (bot, thread, key) in [
            ("bot/one", "thread-1", "request-1"),
            ("bot_1", "thread%2F1", "request-1"),
            ("bot_1", "thread-1", "request 1"),
            ("bot_1", "thread-1", "request:1"),
            ("bot_1", "thread-1", String(repeating: "x", count: 201)),
        ] {
            await #expect(throws: APIError.self) {
                _ = try await client.sendNativeTextFile(file, text: "Send", toBot: bot, threadId: thread, idempotencyKey: key)
            }
        }
        let largeFile = try #require(NativePairedTextFile(data: Data(repeating: 65, count: NativePairedTextFile.maxBytes)))
        for text in [" \t\n", "a\u{0}b", String(repeating: "\"", count: 40_000)] {
            await #expect(throws: NativePairedTextFileInputError.self) {
                _ = try await client.sendNativeTextFile(
                    largeFile, text: text, toBot: "bot_1", threadId: "thread-1", idempotencyKey: "request-1"
                )
            }
        }
        #expect(PairedTextFileProtocol.captured().isEmpty)
    }

    @Test func rejectsUnconfirmedResponsesWithoutRetrying() async throws {
        let (client, session) = buildClient()
        defer { session.invalidateAndCancel() }
        let file = try #require(NativePairedTextFile(data: fileData))
        let otherURL = URL(string: "http://127.0.0.1:8810/api/bots/other/send-text-file")
        let replies: [PairedTextFileProtocol.Reply] = [
            .response(receiptJSON, status: 202),
            .response(receiptJSON, status: 307),
            .response(receiptJSON, url: otherURL),
            .response(#"{"ok":true,"threadId":"thread-1","messageId":"request-1"}"#),
            .response(receiptJSON.replacingOccurrences(of: "thread-1", with: "thread-2")),
            .response(receiptJSON.replacingOccurrences(of: "request-1", with: "request-2")),
            .response(receiptJSON.replacingOccurrences(of: #""textFileBytes":4"#, with: #""textFileBytes":3"#)),
            .response(receiptJSON.replacingOccurrences(of: #""ok":true"#, with: #""ok":true,"queued":true"#)),
            .response(receiptJSON.replacingOccurrences(of: #""ok":true"#, with: #""ok":true,"ignored":"busy""#)),
            .failure(.timedOut),
        ]
        for reply in replies {
            PairedTextFileProtocol.reset(reply)
            await #expect(throws: APIError.self) {
                _ = try await client.sendNativeTextFile(
                    file, text: "Send", toBot: "bot_1", threadId: "thread-1", idempotencyKey: "request-1"
                )
            }
            #expect(PairedTextFileProtocol.captured().count == 1)
        }
    }

    private func buildClient() -> (CompanionClient, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PairedTextFileProtocol.self]
        let session = URLSession(configuration: configuration)
        let client = CompanionClient(
            connection: Connection(name: "Fixture", host: "127.0.0.1", port: 8810),
            token: "fixture-only", session: session
        )
        return (client, session)
    }

    private func fixtureDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }
}

private final class PairedTextFileProtocol: URLProtocol {
    enum Reply {
        case response(String, status: Int = 200, url: URL? = nil)
        case failure(URLError.Code)
    }

    struct Capture {
        let url: URL?
        let method: String?
        let authorization: String?
        let contentType: String?
        let body: Data
    }

    private static let lock = NSLock()
    private static var captures: [Capture] = []
    private static var reply = Reply.response("{}")

    static func reset(_ reply: Reply) {
        lock.withLock {
            captures = []
            self.reply = reply
        }
    }

    static func captured() -> [Capture] { lock.withLock { captures } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let capture = Capture(
            url: url, method: request.httpMethod,
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            contentType: request.value(forHTTPHeaderField: "Content-Type"), body: readBody()
        )
        let reply = Self.lock.withLock {
            Self.captures.append(capture)
            return Self.reply
        }
        switch reply {
        case let .response(body, status, responseURL):
            let response = HTTPURLResponse(
                url: responseURL ?? url, statusCode: status,
                httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .failure(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        }
    }

    override func stopLoading() {}

    private func readBody() -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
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
