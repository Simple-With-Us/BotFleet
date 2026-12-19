import Foundation
import Testing
@testable import CompanionCore

@Suite(.serialized)
struct DocumentFeedbackTests {
    private let name = "8e688196-da3a-449e-87c7-f783d8ee7fb7.txt"

    private var path: String { "/fixture/BotFleet/attachments/\(name)" }

    private func prompt(_ path: String) -> String {
        ChatAttachments.composeMessage(text: "Please read this", attachments: [.init(kind: .file, path: path)])
    }

    private func attachment() throws -> DocumentFeedbackAttachment {
        try #require(DocumentFeedbackAttachment.referenced(in: prompt(path)).first)
    }

    private func conversationFile(role: Message.Role = .user) throws -> ConversationAttachment {
        var message = Message(id: "message-id", role: role, kind: .text, at: 1)
        message.text = prompt(path)
        return try #require(ConversationAttachment(threadID: "thread-id", message: message, path: path))
    }

    @Test func readsOnlyGeneratedTextIDsFromFileTags() throws {
        let file = try attachment()
        #expect(file.path == path)
        #expect(file.fetchPath == "/api/attachments/\(name)")
        #expect(DocumentFeedbackAttachment.referenced(in: prompt(file.fetchPath)).first?.path == file.fetchPath)

        for refused in [
            "https://example.com/attachments/\(name)", "//example.com/attachments/\(name)",
            "/fixture/attachments/../attachments/\(name)", "attachments/\(name)",
            "/fixture/other/\(name)", "/api/attachments/\(name)?x=1",
            "/fixture\u{0085}name/attachments/\(name)", "/fixture\u{2028}name/attachments/\(name)",
            "/fixture\u{2029}name/attachments/\(name)",
            "/api/attachments/\(name)%2Fmore", "/api/attachments/report.txt",
            "/api/attachments/\(name.replacingOccurrences(of: ".txt", with: ".zip"))",
        ] {
            #expect(DocumentFeedbackAttachment.referenced(in: prompt(refused)).isEmpty)
        }
        #expect(DocumentFeedbackAttachment.referenced(in: "<attached-image path=\"\(path)\" />").isEmpty)
        #expect(file.isReferenced(in: prompt(path)))
        #expect(!file.isReferenced(in: prompt(file.fetchPath)), "The same basename cannot stand in for the stored path")
        #expect(!file.isReferenced(in: "The attachment was removed from this message."))
    }

    @Test func aReplacedPromptOrAnUncommittedRowCannotAuthorizeTheRead() throws {
        let file = try attachment()
        var stored = Message(id: "message", role: .user, kind: .text, at: 1)
        stored.text = prompt(path)
        #expect(file.isReferenced(in: stored))

        var bot = Message(id: "message", role: .bot, kind: .text, at: 1)
        bot.text = prompt(path)
        #expect(!file.isReferenced(in: bot))

        stored.queueId = stored.id
        #expect(!file.isReferenced(in: stored))
        stored.queueId = "queue-id"
        stored.queued = true
        #expect(!file.isReferenced(in: stored))
        stored.queued = nil
        stored.queueId = nil
        stored.text = prompt(file.fetchPath)
        #expect(!file.isReferenced(in: stored))
    }

    @Test func carriesTheSelectedOccurrenceAndOriginalUTF16Coordinates() throws {
        let file = try attachment()
        let text = "😀 same\r\nα same\n<script>plain text</script>"
        let range = (text as NSString).range(of: "same", options: .backwards)
        let comment = try DocumentFeedbackComment(attachment: file, text: text, selection: range, note: "Check wording")

        #expect(comment.anchor.kind == "passage")
        #expect(comment.anchor.offset == "😀 same\r\nα ".utf16.count)
        #expect(comment.anchor.length == 4)
        #expect(comment.quote == "same")
        #expect(comment.note == "Check wording")
        #expect(comment.path == path)
        #expect(throws: DocumentFeedbackError.self) {
            try DocumentFeedbackComment(attachment: file, text: text, selection: NSRange(location: 1, length: 1), note: "Half a surrogate")
        }
        #expect(throws: DocumentFeedbackError.self) {
            try DocumentFeedbackComment(attachment: file, text: text, selection: NSRange(location: 0, length: 2), note: " \n")
        }
        #expect(throws: DocumentFeedbackError.self) {
            try DocumentFeedbackComment(
                attachment: file, text: text, selection: range, note: String(repeating: "😀", count: 1_001)
            )
        }
    }

    @Test func refusesBothKindsOfPartialGraphemeBoundary() throws {
        let file = try attachment()
        for grapheme in ["😀", "e\u{301}", "\r\n", "👩‍💻", "🇺🇸"] {
            let text = "a" + grapheme + "z"
            let length = grapheme.utf16.count
            let complete = try DocumentFeedbackComment(
                attachment: file, text: text, selection: NSRange(location: 1, length: length), note: "Keep it."
            )
            #expect(complete.anchor.offset == 1)
            #expect(complete.anchor.length == length)
            #expect(complete.quote.utf16.elementsEqual(grapheme.utf16))
            for selection in [NSRange(location: 1, length: length - 1), NSRange(location: 2, length: length - 1)] {
                #expect(DocumentFeedbackComment.selectedPassage(in: text, selection: selection) == nil)
                #expect(throws: DocumentFeedbackError.self) {
                    try DocumentFeedbackComment(attachment: file, text: text, selection: selection, note: "Keep it.")
                }
            }
        }
        #expect(DocumentFeedbackComment.selectedPassage(in: "text", selection: NSRange(location: 1, length: .max)) == nil)
        #expect(DocumentFeedbackComment.selectedPassage(in: "text", selection: NSRange(location: NSNotFound, length: 1)) == nil)
    }

    @Test func aCanonicallyEquivalentButByteDifferentQuoteGetsItsOwnKey() throws {
        let file = try attachment()
        let original = "a\u{0315}\u{0300}"
        let reordered = "a\u{0300}\u{0315}"
        #expect(original == reordered)
        #expect(!original.utf8.elementsEqual(reordered.utf8))
        var draft = DocumentFeedbackDraft()
        draft.note = "Please retain these exact marks."
        draft.selection = NSRange(location: 0, length: original.utf16.count)

        let first = try draft.prepare(attachment: file, text: original)
        let changed = try draft.prepare(attachment: file, text: reordered)
        let retry = try draft.prepare(attachment: file, text: reordered)
        #expect(first.comment.quote.utf8.elementsEqual(original.utf8))
        #expect(changed.comment.quote.utf8.elementsEqual(reordered.utf8))
        #expect(first.idempotencyKey != changed.idempotencyKey)
        #expect(changed.idempotencyKey == retry.idempotencyKey)
    }

    @Test func sendsAnExactConversationAndStructuredCommentThroughEverySupportedEndpoint() async throws {
        let file = try attachment()
        let (client, session) = buildClient()
        defer { session.invalidateAndCancel() }
        let comment = try DocumentFeedbackComment(
            attachment: file, text: "😀 set this aside", selection: NSRange(location: 3, length: 3), note: "Keep the source."
        )
        let cases: [(DocumentFeedbackDestination, String, String?)] = [
            (.activeBot("bot"), "/api/bots/bot/messages", "task"),
            (.retainedBot("bot"), "/api/bots/bot/threads/task/messages", nil),
            (.room("room"), "/api/groups/room/messages", "task"),
        ]
        for (destination, endpoint, bodyThread) in cases {
            DocumentFeedbackRequest.reset()
            try await client.sendDocumentFeedback(comment, to: destination, threadID: "task", idempotencyKey: "fixture-request")
            let capture = try #require(DocumentFeedbackRequest.captured().first)
            #expect(capture.method == "POST")
            #expect(capture.url == URL(string: "http://127.0.0.1:8810\(endpoint)"))
            #expect(capture.authorization == "Bearer fixture-only")
            #expect(DocumentFeedbackRequest.captured().count == 1)
            let body = try #require(JSONSerialization.jsonObject(with: capture.body) as? [String: Any])
            let comments = try #require(body["fileComments"] as? [[String: Any]])
            let sent = try #require(comments.first)
            #expect(body["threadId"] as? String == bodyThread)
            #expect(body["idempotencyKey"] as? String == "fixture-request")
            #expect(sent["kind"] as? String == "file")
            #expect(sent["path"] as? String == path)
            #expect(sent["anchor"] as? NSDictionary == ["kind": "passage", "offset": 3, "length": 3] as NSDictionary)
            #expect(sent["quote"] as? String == "set")
            #expect(sent["note"] as? String == "Keep the source.")
        }
    }

    @Test func preservesTheDraftAndKeyWhenTheHostDoesNotAcknowledgeAComment() async throws {
        let file = try attachment()
        let (client, session) = buildClient()
        defer { session.invalidateAndCancel() }
        var draft = DocumentFeedbackDraft()
        draft.note = "Check this phrasing"
        draft.selection = NSRange(location: 0, length: 4)
        let original = try draft.prepare(attachment: file, text: "word word")
        DocumentFeedbackRequest.reset(status: 202, data: Data(#"{"ok":true,"ignored":"self_echo"}"#.utf8))

        await #expect(throws: APIError.self) {
            try await client.sendDocumentFeedback(original.comment, to: .retainedBot("bot"), threadID: "task", idempotencyKey: original.idempotencyKey)
        }
        #expect(draft.note == "Check this phrasing")
        #expect(draft.selection.location == 0)
        let retry = try draft.prepare(attachment: file, text: "word word")
        #expect(retry.idempotencyKey == original.idempotencyKey)
        #expect(DocumentFeedbackRequest.captured().count == 1)
        draft.selection = NSRange(location: 5, length: 4)
        let newSelection = try draft.prepare(attachment: file, text: "word word")
        #expect(newSelection.comment.quote == original.comment.quote)
        #expect(newSelection.idempotencyKey != original.idempotencyKey)
    }

    @Test func readsOnlyBoundedUTF8ThroughTheAuthenticatedAttachmentRoute() async throws {
        let file = try attachment()
        let (client, session) = buildClient()
        defer { session.invalidateAndCancel() }
        let literal = "\u{FEFF} <script>literal text</script>\r\n😀"
        DocumentFeedbackRequest.reset(contentType: "text/plain; charset=utf-8", data: Data(literal.utf8))
        let savedFile = try conversationFile()
        let text = try await client.documentText(for: file, in: savedFile)
        #expect(text.utf8.elementsEqual(literal.utf8))
        let capture = try #require(DocumentFeedbackRequest.captured().first)
        #expect(capture.url == URL(string: "http://127.0.0.1:8810/api/threads/thread-id/messages/message-id/attachments/\(name)"))
        #expect(capture.authorization == "Bearer fixture-only")
        #expect(capture.method == "GET")
        #expect(capture.contentRange == nil)
        #expect(capture.contentLength == literal.utf8.count)

        DocumentFeedbackRequest.reset(contentType: "text/html", data: Data(literal.utf8))
        await #expect(throws: (any Error).self) { try await client.documentText(for: file, in: savedFile) }
        DocumentFeedbackRequest.reset(contentType: "text/plain", data: Data([0, 0xFF]))
        await #expect(throws: (any Error).self) { try await client.documentText(for: file, in: savedFile) }
        DocumentFeedbackRequest.reset(contentType: "text/plain", data: Data(repeating: 97, count: DocumentFeedbackAttachment.maxBytes + 1))
        await #expect(throws: (any Error).self) { try await client.documentText(for: file, in: savedFile) }
        DocumentFeedbackRequest.reset(status: 206, contentType: "text/plain", data: Data(literal.utf8))
        await #expect(throws: (any Error).self) { try await client.documentText(for: file, in: savedFile) }
        DocumentFeedbackRequest.reset(contentType: "text/plain", data: Data(literal.utf8), contentRange: "bytes 0-1/2")
        await #expect(throws: (any Error).self) { try await client.documentText(for: file, in: savedFile) }
        DocumentFeedbackRequest.reset(contentType: "text/plain", data: Data(literal.utf8), contentLength: DocumentFeedbackAttachment.maxBytes + 1)
        await #expect(throws: (any Error).self) { try await client.documentText(for: file, in: savedFile) }
        DocumentFeedbackRequest.reset(contentType: "text/plain", data: Data(literal.utf8), contentLength: 0)
        await #expect(throws: (any Error).self) { try await client.documentText(for: file, in: savedFile) }
        DocumentFeedbackRequest.reset(
            status: 302, contentType: "text/plain", data: Data(literal.utf8),
            redirectURL: URL(string: "https://example.invalid/\(name)")
        )
        await #expect(throws: (any Error).self) { try await client.documentText(for: file, in: savedFile) }
        #expect(DocumentFeedbackRequest.captured().count == 1)
        #expect(DocumentFeedbackRequest.captured().first?.url == URL(string: "http://127.0.0.1:8810/api/threads/thread-id/messages/message-id/attachments/\(name)"))
    }

    @Test func refusesUnpairedOrNonUserConversationFileBeforeSending() async throws {
        let file = try attachment()
        let (client, session) = buildClient()
        defer { session.invalidateAndCancel() }

        DocumentFeedbackRequest.reset()
        let otherPath = "/different/root/attachments/\(name)"
        let sameBasename = try #require(DocumentFeedbackAttachment.referenced(in: prompt(otherPath)).first)
        let savedFile = try conversationFile()
        await #expect(throws: (any Error).self) { try await client.documentText(for: sameBasename, in: savedFile) }
        #expect(DocumentFeedbackRequest.captured().isEmpty)

        let botFile = try conversationFile(role: .bot)
        await #expect(throws: (any Error).self) { try await client.documentText(for: file, in: botFile) }
        #expect(DocumentFeedbackRequest.captured().isEmpty)
    }

    private func buildClient() -> (CompanionClient, URLSession) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DocumentFeedbackRequest.self]
        let session = URLSession(configuration: configuration)
        let client = CompanionClient(
            connection: Connection(name: "Fixture", host: "127.0.0.1", port: 8810),
            token: "fixture-only", session: session
        )
        return (client, session)
    }
}

private final class DocumentFeedbackRequest: URLProtocol {
    struct Capture {
        let method: String?
        let url: URL
        let authorization: String?
        let body: Data
        let contentRange: String?
        let contentLength: Int?
    }

    private static let lock = NSLock()
    private static var captures: [Capture] = []
    private static var status = 200
    private static var contentType = "application/json"
    private static var contentRange: String?
    private static var contentLength: Int?
    private static var redirectURL: URL?
    private static var data = Data(#"{"ok":true}"#.utf8)

    static func reset(status: Int = 200, contentType: String = "application/json", data: Data = Data(#"{"ok":true}"#.utf8), contentRange: String? = nil, contentLength: Int? = nil, redirectURL: URL? = nil) {
        lock.withLock {
            captures = []
            self.status = status
            self.contentType = contentType
            self.data = data
            self.contentRange = contentRange
            self.contentLength = contentLength
            self.redirectURL = redirectURL
        }
    }

    static func captured() -> [Capture] { lock.withLock { captures } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        let (response, data, redirectURL) = Self.lock.withLock {
            Self.captures.append(Capture(
                method: request.httpMethod, url: url,
                authorization: request.value(forHTTPHeaderField: "Authorization"), body: readBody(),
                contentRange: Self.contentRange, contentLength: Self.contentLength ?? Self.data.count
            ))
            var headers = ["Content-Type": Self.contentType, "Content-Length": String(Self.contentLength ?? Self.data.count)]
            if let range = Self.contentRange { headers["Content-Range"] = range }
            if let redirect = Self.redirectURL { headers["Location"] = redirect.absoluteString }
            return (HTTPURLResponse(
                url: url, statusCode: Self.status, httpVersion: "HTTP/1.1", headerFields: headers
            )!, Self.data, Self.redirectURL)
        }
        if let redirectURL {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: redirectURL), redirectResponse: response)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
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
