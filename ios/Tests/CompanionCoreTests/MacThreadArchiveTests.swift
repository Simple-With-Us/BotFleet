// Per-thread archive in the Mac window (BF-2769).
//
// Two halves to hold: the rules the window reads -- which conversation is
// where -- and the wire contract, where the archive travels as one boolean
// on the task PATCH and a refusal carries the harness's own sentence.
import Foundation
import XCTest
@testable import CompanionCore

final class MacThreadArchiveTests: XCTestCase {
    private func task(
        _ id: String,
        title: String,
        createdAt: Double,
        lastActivity: Double? = nil,
        archivedAt: Double? = nil
    ) throws -> BotTask {
        let activity = lastActivity.map { ",\"lastActivity\":\($0)" } ?? ""
        let archive = archivedAt.map { ",\"archivedAt\":\($0)" } ?? ""
        let json = #"{"threadId":"\#(id)","title":"\#(title)","createdAt":\#(createdAt)\#(activity)\#(archive)}"#.data(using: .utf8)!
        return try JSONDecoder().decode(BotTask.self, from: json)
    }

    /// A bot from the paged fixture, with the active conversation and the
    /// conversations the case names.
    private func bot(active: String, tasks: [BotTask]) throws -> Bot {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "bots-paged", withExtension: "json", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "bots-paged", withExtension: "json")
        )
        var record = try JSONDecoder().decode(Fleet.self, from: try Data(contentsOf: url)).bots[0]
        record.threadId = active
        record.tasks = tasks
        return record
    }

    func testOnlyAnExplicitArchiveCapabilityEnablesWrites() throws {
        let legacy = try task("b", title: "Keep me", createdAt: 1)
        XCTAssertNil(legacy.supportsThreadArchive)
        let json = #"{"threadId":"b","title":"Keep me","createdAt":1,"supportsThreadArchive":true}"#
        let current = try JSONDecoder().decode(BotTask.self, from: Data(json.utf8))
        XCTAssertEqual(current.supportsThreadArchive, true)
    }

    // MARK: - Which conversation is where

    func testPhoneKeepsTheReadPinVisibleAndListsOtherArchivedTasksOnlyOnce() throws {
        let bot = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 1, archivedAt: 40),
            try task("b", title: "Reading", createdAt: 2, archivedAt: 20),
            try task("c", title: "Recent", createdAt: 3, archivedAt: 30),
            try task("d", title: "Live", createdAt: 4)
        ])
        let open = PhoneThreadArchive(bot: bot, viewing: "b")
        XCTAssertEqual(open.visible.map(\.threadId), ["d", "b"])
        XCTAssertEqual(open.archived.map(\.threadId), ["a", "c"])
        let back = PhoneThreadArchive(bot: bot, viewing: nil)
        XCTAssertEqual(back.visible.map(\.threadId), ["d", "a"])
        XCTAssertEqual(back.archived.map(\.threadId), ["c", "b"])
        XCTAssertEqual(bot.threadId, "a")
    }

    func testPhoneFoldsOnlyTheArchiveStampAndRefusesStaleOrUnrelatedReplies() throws {
        let original = try task("b", title: "Old", createdAt: 1)
        let renamed = try task("b", title: "New", createdAt: 1)
        let owner = try bot(active: "a", tasks: [renamed])
        var state = CompanionState()
        state.bots = [owner]
        var reply = original
        reply.archivedAt = 42
        XCTAssertFalse(state.applyArchiveReply(reply, botID: "different", original: original, archived: true))
        XCTAssertFalse(state.applyArchiveReply(reply, botID: owner.id, original: original, archived: false))
        let wrong = try task("a", title: "Different", createdAt: 1, archivedAt: 20)
        XCTAssertFalse(state.applyArchiveReply(wrong, botID: owner.id, original: original, archived: true))
        XCTAssertTrue(state.applyArchiveReply(reply, botID: owner.id, original: original, archived: true))
        XCTAssertEqual(state.bots[0].tasks?.first?.title, "New")
        XCTAssertEqual(state.bots[0].tasks?.first?.archivedAt, 42)
        XCTAssertFalse(state.applyArchiveReply(reply, botID: owner.id, original: original, archived: true))
        XCTAssertTrue(state.applyArchiveReply(original, botID: owner.id, original: reply, archived: false))
        XCTAssertNil(state.bots[0].tasks?.first?.archivedAt)
        XCTAssertEqual(state.bots[0].threadId, "a")
    }

    func testAnArchivedConversationIsOutOfTheConversationsListAndUnderArchived() throws {
        let bot = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 9),
            try task("live", title: "Live", createdAt: 5, lastActivity: 8),
            try task("away", title: "Away", createdAt: 1, lastActivity: 2, archivedAt: 1_700_000_000_000),
        ])
        XCTAssertEqual(MacThreadArchive.activeThreads(of: bot).map(\.threadId), ["live"])
        XCTAssertEqual(MacThreadArchive.archivedThreads(of: bot).map(\.threadId), ["away"])
    }

    func testTheConversationOnScreenStaysPutWhileItIsArchived() throws {
        let bot = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 9),
            try task("read", title: "Read", createdAt: 5, lastActivity: 8, archivedAt: 1_700_000_000_000),
            try task("away", title: "Away", createdAt: 1, lastActivity: 2, archivedAt: 1_700_000_000_000),
        ])
        XCTAssertEqual(
            MacThreadArchive.activeThreads(of: bot, keepInPlace: "read").map(\.threadId),
            ["read"],
            "archiving never moves the conversation out from under the person reading it"
        )
        XCTAssertEqual(
            MacThreadArchive.archivedThreads(of: bot, keepInPlace: "read").map(\.threadId),
            ["away"],
            "the conversation on screen is not repeated under Archived"
        )
    }

    func testTheArchivedConversationsAreNewestFirst() throws {
        let bot = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 9),
            try task("older", title: "Older", createdAt: 1, lastActivity: 2, archivedAt: 10),
            try task("newer", title: "Newer", createdAt: 5, lastActivity: 8, archivedAt: 11),
            try task("opened", title: "Opened", createdAt: 6, archivedAt: 12),
        ])
        XCTAssertEqual(MacThreadArchive.archivedThreads(of: bot).map(\.threadId), ["newer", "opened", "older"])
    }

    func testTwoArchivedConversationsWithTheSameMomentKeepTheirIdOrder() throws {
        let bot = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 9),
            try task("b", title: "B", createdAt: 4, archivedAt: 10),
            try task("c", title: "C", createdAt: 4, archivedAt: 11),
        ])
        XCTAssertEqual(MacThreadArchive.archivedThreads(of: bot).map(\.threadId), ["b", "c"])
    }

    // MARK: - The bot's own conversation

    func testTheBotsOwnConversationCanBeArchivedToo() throws {
        let bot = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 9, archivedAt: 1_700_000_000_000),
            try task("b", title: "B", createdAt: 2),
        ])
        XCTAssertEqual(MacThreadArchive.archivedMainThread(of: bot)?.threadId, "a")
        XCTAssertEqual(MacThreadArchive.activeThreads(of: bot).map(\.threadId), ["b"])
    }

    func testTheBotsOwnConversationStaysPutWhileItIsOnScreen() throws {
        let bot = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 9, archivedAt: 1_700_000_000_000),
            try task("b", title: "B", createdAt: 2),
        ])
        XCTAssertNil(
            MacThreadArchive.archivedMainThread(of: bot, onScreen: true),
            "archiving never moves the conversation out from under the person reading it"
        )
        XCTAssertEqual(
            MacThreadArchive.archivedMainThreadTask(of: bot)?.threadId,
            "a",
            "the row's own action is still Unarchive while it stays put"
        )
    }

    func testABotWhoseOwnConversationIsLiveHasNoArchivedMainThread() throws {
        let bot = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 9),
            try task("b", title: "B", createdAt: 2),
        ])
        XCTAssertNil(MacThreadArchive.archivedMainThread(of: bot))
    }

    func testABotTheRosterDoesNotListHasNoArchivedMainThread() throws {
        let bot = try bot(active: "a", tasks: [])
        XCTAssertNil(MacThreadArchive.archivedMainThread(of: bot))
    }

    // MARK: - The stamp

    func testAStampSaysArchivedAndNeverExpiresOnItsOwn() throws {
        let live = try task("t", title: "T", createdAt: 1)
        let stamp = try task("t", title: "T", createdAt: 1, archivedAt: 1)
        XCTAssertFalse(MacThreadArchive.isArchived(live))
        XCTAssertTrue(
            MacThreadArchive.isArchived(stamp),
            "the stamp is not a clock: an archive never expires on its own"
        )
    }

    func testAnOlderHarnessThatNeverHeardOfTheArchiveStillDecodes() throws {
        let json = Data(#"{"threadId":"t1","title":"Nightly","createdAt":1}"#.utf8)
        let decoded = try JSONDecoder().decode(BotTask.self, from: json)
        XCTAssertNil(decoded.archivedAt)
        XCTAssertFalse(MacThreadArchive.isArchived(decoded))
    }

    // MARK: - The lists change nothing

    func testTheListsDoNotChangeTheBot() throws {
        let bot = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 1),
            try task("b", title: "B", createdAt: 2, archivedAt: 10),
        ])
        _ = MacThreadArchive.activeThreads(of: bot)
        _ = MacThreadArchive.archivedThreads(of: bot)
        _ = MacThreadArchive.archivedMainThread(of: bot)
        XCTAssertEqual(bot.threadId, "a")
        XCTAssertEqual(bot.tasks?.map(\.threadId), ["a", "b"])
        XCTAssertEqual(bot.tasks?.last?.archivedAt, 10)
    }
}

private final class ArchiveRequestStub: URLProtocol {
    static var capturedRequest: URLRequest?
    static var capturedBody: Data?
    static var requestCount = 0
    static var statusCode = 200
    static var responseBody = Data(#"{"task":{"threadId":"thread-1","title":"Away","createdAt":1}}"#.utf8)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requestCount += 1
        Self.capturedRequest = request
        Self.capturedBody = Self.readBody(from: request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: Self.statusCode, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.responseBody)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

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

final class MacThreadArchiveClientTests: XCTestCase {
    private var session: URLSession!
    private var client: CompanionClient!

    override func setUp() {
        super.setUp()
        ArchiveRequestStub.capturedRequest = nil
        ArchiveRequestStub.capturedBody = nil
        ArchiveRequestStub.requestCount = 0
        ArchiveRequestStub.statusCode = 200
        ArchiveRequestStub.responseBody = Data(#"{"task":{"threadId":"thread-1","title":"Away","createdAt":1}}"#.utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArchiveRequestStub.self]
        session = URLSession(configuration: configuration)
        client = CompanionClient(
            connection: Connection(name: "Mac", host: "127.0.0.1", port: 8810),
            token: "paired-token",
            session: session
        )
    }

    override func tearDown() {
        session.invalidateAndCancel()
        session = nil
        client = nil
        super.tearDown()
    }

    func testArchivingTravelsAsOneBooleanOnTheTaskPatch() async throws {
        ArchiveRequestStub.responseBody = Data(#"{"task":{"threadId":"thread-1","title":"Away","createdAt":1,"archivedAt":2}}"#.utf8)
        let task = try await client.archiveTask(botId: "scout", threadId: "thread-1", archived: true)

        let request = try XCTUnwrap(ArchiveRequestStub.capturedRequest)
        XCTAssertEqual(request.httpMethod, "PATCH")
        XCTAssertEqual(request.url?.path, "/api/bots/scout/tasks/thread-1")
        // The route is already on the companion allowlist as the task patch;
        // archiving adds a field to it rather than a new door.
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer paired-token")

        let body = try XCTUnwrap(Self.body())
        XCTAssertEqual(body.keys.sorted(), ["archived"], "only the one field travels")
        XCTAssertEqual(body["archived"] as? Bool, true)
        XCTAssertEqual(task.threadId, "thread-1", "the harness answers with the thread as it now stands")
    }

    func testUnarchivingTravelsAsFalse() async throws {
        _ = try await client.archiveTask(botId: "scout", threadId: "thread-1", archived: false)
        let body = try XCTUnwrap(Self.body())
        XCTAssertEqual(body.keys.sorted(), ["archived"])
        XCTAssertEqual(body["archived"] as? Bool, false)
    }

    func testAnUnconfirmedArchiveDoesNotLookSuccessful() async throws {
        do {
            _ = try await client.archiveTask(botId: "scout", threadId: "thread-1", archived: true)
            XCTFail("No archive stamp")
        } catch let error as APIError {
            XCTAssertTrue(error.localizedDescription.contains("did not confirm"))
        }
        XCTAssertEqual(ArchiveRequestStub.requestCount, 1)
    }

    func testARefusedArchiveCarriesTheHarnessSentence() async throws {
        ArchiveRequestStub.statusCode = 409
        ArchiveRequestStub.responseBody = Data(#"{"error":"this task is running — stop it first"}"#.utf8)

        do {
            _ = try await client.archiveTask(botId: "scout", threadId: "thread-1", archived: true)
            XCTFail("a 409 must throw")
        } catch let error as APIError {
            XCTAssertEqual(error.errorDescription, "this task is running — stop it first")
        }
        XCTAssertEqual(ArchiveRequestStub.requestCount, 1, "a refusal is not retried")
    }

    private static func body() throws -> [String: Any] {
        let data = try XCTUnwrap(ArchiveRequestStub.capturedBody)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}
