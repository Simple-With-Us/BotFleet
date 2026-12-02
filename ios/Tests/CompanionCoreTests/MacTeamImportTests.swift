#if os(macOS)
import Foundation
import XCTest
@testable import CompanionCore

final class MacTeamImportTests: XCTestCase {
    func testExportedMarkdownTravelsAsAJSONString() throws {
        let markdown = "---\nbotmrr: 1\n---\n\n# Night Shift\n"
        let body = try MacTeamImport.fileBody(Data(markdown.utf8), extension: "md")
        XCTAssertEqual(try JSONDecoder().decode(String.self, from: body), markdown)
    }

    func testJSONFileBytesAreKeptAndNonObjectsAreRefused() throws {
        let file = Data(#"{ "format": "botfleet.team", "version": 2 }"#.utf8)
        XCTAssertEqual(try MacTeamImport.fileBody(file, extension: "json"), file)
        XCTAssertThrowsError(try MacTeamImport.fileBody(Data("[]".utf8), extension: "json"))
        XCTAssertThrowsError(try MacTeamImport.fileBody(Data([0xff]), extension: "md"))
        XCTAssertThrowsError(try MacTeamImport.fileBody(Data(repeating: 0x61, count: 1_000_001), extension: "md"))
    }

    func testScoutKeepsTheManifestsPersonaAndAddsOnlySelectedDirectoryBots() throws {
        let scout = try JSONDecoder().decode(MacTeamImport.Scout.self, from: Data(#"""
        {"profile":{"name":"Research"},"suggestion":{"roomName":"Research Desk","manifest":{
          "format":"botfleet.team","version":2,"team":{"name":"Research Team","members":[
          {"key":"lead","name":"Ada","title":"Lead","description":"Source the brief.","appearance":{"color":"blue"}}
        ]}}}}
        """#.utf8))
        let directory = try JSONDecoder().decode([MacTeamImport.Candidate].self, from: Data(#"""
        [{"slug":"reader","name":"Reader","category":"Research","prompt":"Check citations."},
         {"slug":"writer","name":"Writer","category":"Writing","prompt":"Edit copy."}]
        """#.utf8))
        let sent = try scout.document(adding: directory, selected: ["reader"])
        let expected = Data(#"""
        {"format":"botfleet.team","version":2,"team":{"name":"Research Team","members":[
          {"key":"lead","name":"Ada","title":"Lead","description":"Source the brief.","appearance":{"color":"blue"}},
          {"key":"dir-reader","name":"Reader","title":"Research","description":"Check citations.","appearance":{"color":"purple"}}
        ]}}
        """#.utf8)
        XCTAssertEqual(scout.suggestion.roomName, "Research Desk")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: sent) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: expected) as? NSDictionary)
    }

    func testDefiniteImportRefusalIsRetryableButUnknownOutcomeIsNot() {
        XCTAssertTrue(MacTeamImport.canRetryImport(after: APIError.status(code: 400, message: "Folder not found")))
        XCTAssertFalse(MacTeamImport.canRetryImport(after: APIError.status(code: 502, message: nil)))
        XCTAssertFalse(MacTeamImport.canRetryImport(after: APIError.transport("Connection dropped")))
    }

    func testUndoOnlyUsesTheReceiptAndRestoresChiefsLast() throws {
        let receipt = try JSONDecoder().decode(MacTeamImport.Receipt.self, from: Data(#"""
        {"name":"New Team","bots":[{"id":"new-bot"}],"group":{"id":"new-room"},
         "groups":[{"id":"new-room"}],"routines":[{"id":"new-routine"}],
         "archived":[{"id":"previous-chief","chiefOfStaff":true},{"id":"previous-bot","chiefOfStaff":false}]}
        """#.utf8))
        XCTAssertEqual(receipt.undoSteps, [
            .deleteRoutine("new-routine"), .deleteRoom("new-room"), .archiveBot("new-bot"),
            .restoreBot("previous-bot", chief: false), .restoreBot("previous-chief", chief: true),
        ])
    }

    func testProjectRequestKeepsFolderAndRoomAsSeparateQueryItems() {
        let mode = MacTeamImport.Mode.project(folder: "/work/R+D & tests", room: "Desk #1")
        XCTAssertEqual(mode.query, [
            URLQueryItem(name: "mode", value: "project"),
            URLQueryItem(name: "cwd", value: "/work/R+D & tests"),
            URLQueryItem(name: "room", value: "Desk #1"),
        ])
        XCTAssertEqual(MacTeamImport.Mode.add.query, [URLQueryItem(name: "mode", value: "add")])
    }

    func testComputerTransportDoesNotTreatAPlusAsAQuerySpace() throws {
        var url = try XCTUnwrap(URLComponents(string: "http://localhost/api/teams/scout"))
        url.percentEncodedQuery = CompanionClient.computerQuery([URLQueryItem(name: "cwd", value: "/R+D & tests")])
        XCTAssertEqual(url.percentEncodedQuery, "cwd=/R%2BD%20%26%20tests")
        XCTAssertEqual(url.queryItems, [URLQueryItem(name: "cwd", value: "/R+D & tests")])
    }
}

private final class TeamImportRequestStub: URLProtocol {
    private(set) static var lastRequest: URLRequest?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lastRequest = request
        let importing = request.url?.path == "/api/teams/import"
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: importing ? 201 : 404, httpVersion: nil, headerFields: nil)
        else { return }
        let body = importing ? #"{"name":"Desk","bots":[{"id":"created"}]}"# : #"{"error":"no such bot"}"#
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

extension MacTeamImportTests {
    private func makeStubClient() -> CompanionClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TeamImportRequestStub.self]
        return CompanionClient(
            connection: Connection(name: "Fixture", host: "127.0.0.1", port: 8810), token: nil,
            session: URLSession(configuration: configuration)
        )
    }

    func testImportSendsTheProjectQueryToTheHarness() async throws {
        let client = makeStubClient()
        let receipt = try await client.importTeam(document: Data("{}".utf8), mode: .project(folder: "/R+D & tests", room: "Desk #1"))
        let request = try XCTUnwrap(TeamImportRequestStub.lastRequest)
        XCTAssertEqual(receipt.bots.map(\.id), ["created"])
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path, "/api/teams/import")
        XCTAssertEqual(request.url?.query, "mode=project&cwd=/R%2BD%20%26%20tests&room=Desk%20%231")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
    }

    func testUndoKeepsTheRestoreFenceAndCanContinueAfter404() async throws {
        let client = makeStubClient()
        let icon = try await client.undoTeamImportStep(.archiveBot("already-removed"))
        XCTAssertNil(icon)
        XCTAssertEqual(TeamImportRequestStub.lastRequest?.httpMethod, "PATCH")
        XCTAssertEqual(TeamImportRequestStub.lastRequest?.url?.path, "/api/bots/already-removed")
        let formerChief = try await client.undoTeamImportStep(.restoreBot("former-chief", chief: true))
        XCTAssertNil(formerChief)
        XCTAssertEqual(TeamImportRequestStub.lastRequest?.url?.query, "preserveSectionChief=true")
    }
}
#endif
