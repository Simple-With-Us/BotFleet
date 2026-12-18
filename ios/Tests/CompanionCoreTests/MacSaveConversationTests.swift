import Foundation
import XCTest
@testable import CompanionCore

final class MacSaveConversationTests: XCTestCase {
    func testNativeSaveSpansMultipleDatabasePagesAndKeepsTheExactOwner() async throws {
        let db = try DatabaseService(path: ":memory:")
        let bot = try fixtureBot()
        try await db.upsertBot(.init(id: bot.id, name: bot.name, threadId: bot.threadId, createdAt: 1, rawJSON: rawBot))
        try await db.upsertThread(.init(id: bot.threadId, title: "Main", botId: bot.id))
        try await db.upsertThread(.init(id: "secondary", title: "Secondary", botId: bot.id))
        let room = fixtureRoom()
        try await db.insertNativeRoom(room)
        try await db.save(.init(id: "elsewhere", threadId: room.threadId, role: "user", content: "Room-only words"))
        try await db.save(.init(id: "other-thread", threadId: bot.threadId, role: "user", content: "Main-only words"))
        for index in 0..<503 {
            let id = String(format: "m-%03d", index)
            try await db.save(.init(id: id, threadId: "secondary", role: "user", content: "Topic row \(id)", createdAt: 1))
        }

        let secondary = native(.bot(bot.id), threadID: "secondary")
        let result = try await NativeConversationTranscriptExport.export(database: db, for: secondary, format: .json)
        XCTAssertEqual(result.filename, "Secondary.json")
        let document = try JSONDecoder().decode(Document.self, from: result.data)
        XCTAssertEqual(document.threadId, "secondary")
        XCTAssertEqual(document.messages.map(\.id), (0..<503).map { String(format: "m-%03d", $0) })
        XCTAssertFalse(String(decoding: result.data, as: UTF8.self).contains("only words"))

        let roomResult = try await NativeConversationTranscriptExport.export(
            database: db, for: native(.room(room.id), threadID: room.threadId), format: .markdown
        )
        XCTAssertTrue(String(decoding: roomResult.data, as: UTF8.self).contains("Room-only words"))

        do {
            _ = try await NativeConversationTranscriptExport.export(
                database: db, for: native(.room(room.id), threadID: "secondary"), format: .json
            )
            XCTFail("An unrelated room must not export a bot's thread.")
        } catch NativeConversationTranscriptExport.ExportError.unavailable {}
    }

    func testHostedFormatsUseOnlyTheReadableProjectionOfTheActivePath() async throws {
        let data = Data(#"""
        {"name":"Release Notes","threadId":"secondary","messages":[
          {"id":"first","kind":"text","role":"user","at":1,"text":"First **idea**\n\n<attached-file path=\"/private/fixture/report.txt\">",
           "audio":[{"path":"/private/fixture/reply.wav","mime":"audio/wav"}],"fileComments":[{"selectedText":"private annotation"}]},
          {"id":"second","parentId":"first","kind":"options","role":"bot","at":2,
           "card":{"title":"Confirm","subtitle":"Proceed?","options":["Yes"],"answered":"Yes","requestId":"private request","allowKey":"private grant"}},
          {"id":"third","parentId":"second","kind":"screen","role":"bot","at":3,"png":"screen pixels"}]}
        """#.utf8)

        let markdown = try await NativeConversationTranscriptExport.renderHosted(
            data, threadId: "secondary", botName: "Ada", format: .markdown
        )
        XCTAssertEqual(markdown.filename, "Release Notes.md")
        let source = String(decoding: markdown.data, as: UTF8.self)
        XCTAssertTrue(source.contains("**User:**\n\nFirst **idea**"))
        XCTAssertTrue(source.contains("[file attachment]"))
        XCTAssertTrue(source.contains("[screen capture]"))

        let json = try await NativeConversationTranscriptExport.renderHosted(
            data, threadId: "secondary", botName: "Ada", format: .json
        )
        let document = try JSONDecoder().decode(Document.self, from: json.data)
        XCTAssertEqual(document.messages.map(\.id), ["first", "second", "third"])
        for payload in [source, String(decoding: json.data, as: UTF8.self)] {
            for privateValue in ["/private/", "private annotation", "private request", "private grant", "screen pixels"] {
                XCTAssertFalse(payload.contains(privateValue))
            }
        }
    }

    func testHostedProjectionRejectsAnotherThreadPartialPageOrBrokenAncestry() async throws {
        let invalid = [
            #"{"name":"Other","threadId":"elsewhere","messages":[]}"#,
            #"{"name":"This","threadId":"secondary","hasMore":true,"messages":[]}"#,
            #"{"name":"This","threadId":"secondary","messages":[{"id":"a","kind":"text","role":"bot","at":1,"parentId":"missing"}]}"#,
            #"{"name":"This","threadId":"secondary","messages":[{"id":"a","kind":"text","role":"bot","at":1},{"id":"a","kind":"text","role":"bot","at":2}]}"#,
            #"{"name":"This","threadId":"secondary","messages":["#,
        ]
        for response in invalid {
            do {
                _ = try await NativeConversationTranscriptExport.renderHosted(
                    Data(response.utf8), threadId: "secondary", botName: nil, format: .json
                )
                XCTFail("An invalid receipt cannot become an export.")
            } catch NativeConversationTranscriptExport.ExportError.incomplete {}
        }
        do {
            _ = try await NativeConversationTranscriptExport.renderHosted(
                Data(#"{"name":"This","threadId":"secondary","messages":[]}"#.utf8),
                threadId: "secondary", botName: nil, expectedLeafID: "last-known-reply", format: .json
            )
            XCTFail("An empty export cannot confirm a known branch leaf.")
        } catch NativeConversationTranscriptExport.ExportError.incomplete {}
    }

    func testHostedClientRequiresTheExactOriginAndACompleteJSONResponse() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ConversationExportProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        for scenario in ["complete", "different-origin", "partial"] {
            let connection = try XCTUnwrap(Connection.parse("https://\(scenario).example"))
            let origin = try XCTUnwrap(connection.baseURL)
            let target = MacComposerTarget(generation: UUID(), address: .init(
                host: .server(recordID: "saved", hostID: "host", origin: origin),
                destination: .bot("bot-a"), threadId: "secondary"
            ))
            let client = CompanionClient(connection: connection, token: "fixture-token", session: session)
            do {
                let result = try await client.exportConversation(for: target, botName: "Ada", format: .json)
                XCTAssertEqual(scenario, "complete")
                XCTAssertEqual(try JSONDecoder().decode(Document.self, from: result.data).threadId, "secondary")
            } catch let error as SavedHostError {
                XCTAssertEqual(scenario, "different-origin")
                XCTAssertEqual(error, .differentOrigin)
            } catch NativeConversationTranscriptExport.ExportError.unavailable {
                XCTAssertEqual(scenario, "partial")
            }
        }
    }

    func testSelectedOwnerMustBeUnambiguousOnTheCurrentRoster() throws {
        let bot = try fixtureBot()
        let room = fixtureRoom()
        var state = CompanionState()
        state.hydrate(Fleet(bots: [bot], groups: [room]))
        XCTAssertTrue(NativeConversationTranscriptExport.isOwned(native(.bot(bot.id), threadID: "secondary"), in: state))
        XCTAssertTrue(NativeConversationTranscriptExport.isOwned(native(.room(room.id), threadID: room.threadId), in: state))
        XCTAssertFalse(NativeConversationTranscriptExport.isOwned(native(.room(room.id), threadID: "secondary"), in: state))
        var conflictingRoom = room
        conflictingRoom.threadId = "secondary"
        state.hydrate(Fleet(bots: [bot], groups: [conflictingRoom]))
        XCTAssertFalse(NativeConversationTranscriptExport.isOwned(native(.bot(bot.id), threadID: "secondary"), in: state))
    }

    private struct Document: Decodable { let threadId: String; let messages: [Message] }

    private func native(_ owner: MacComposerDestination, threadID: String) -> MacComposerTarget {
        .init(generation: UUID(), address: .init(host: .nativeThisMac, destination: owner, threadId: threadID))
    }

    private var rawBot: String {
        #"""
        {"id":"bot-a","threadId":"thread-a","name":"Ada","title":"Assistant","description":"",
         "notifications":false,"color":"blue","unread":false,"modelSelection":{"instanceId":"claude","model":"sonnet"},
         "createdAt":1,"tasks":[{"threadId":"secondary","title":"Secondary","createdAt":1}]}
        """#
    }

    private func fixtureBot() throws -> Bot { try JSONDecoder().decode(Bot.self, from: Data(rawBot.utf8)) }

    private func fixtureRoom() -> Room {
        Room(id: "room-a", threadId: "room-thread", name: "Room", memberIds: ["bot-a"],
             defaultResponder: .init(kind: "mentions"), bulletin: "", unread: false, createdAt: 1_000)
    }
}

private final class ConversationExportProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let host = url.host else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(url.path, "/api/threads/secondary/export")
        XCTAssertEqual(url.query, "format=json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        let responseURL = host == "different-origin.example" ? URL(string: "https://different.example/")! : url
        let data = Data(#"{"name":"Topic","threadId":"secondary","messages":[]}"#.utf8)
        let response = HTTPURLResponse(
            url: responseURL, statusCode: host == "partial.example" ? 206 : 200,
            httpVersion: nil, headerFields: ["Content-Type": "application/json", "Content-Length": "\(data.count)"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}
