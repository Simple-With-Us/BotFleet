// The conversations the Mac window lists for a bot beside its active one
// (BF-2727).
import XCTest
@testable import CompanionCore

final class MacThreadListTests: XCTestCase {
    private func task(_ id: String, title: String, createdAt: Double, lastActivity: Double? = nil) throws -> BotTask {
        let activity = lastActivity.map { ",\"lastActivity\":\($0)" } ?? ""
        let json = #"{"threadId":"\#(id)","title":"\#(title)","createdAt":\#(createdAt)\#(activity)}"#.data(using: .utf8)!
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

    // MARK: - The list

    func testListsTheOtherConversationsNewestFirstAndLeavesTheActiveOneOut() throws {
        let bot = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 9),
            try task("old", title: "Older", createdAt: 1, lastActivity: 2),
            try task("new", title: "Newer", createdAt: 5, lastActivity: 8),
        ])
        XCTAssertEqual(MacThreadList.otherThreads(of: bot).map(\.threadId), ["new", "old"])
    }

    func testAConversationWithNoActivityIsPlacedByWhenItWasOpened() throws {
        let bot = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 9),
            try task("stamped", title: "Stamped", createdAt: 1, lastActivity: 3),
            try task("opened", title: "Opened", createdAt: 6),
        ])
        XCTAssertEqual(MacThreadList.otherThreads(of: bot).map(\.threadId), ["opened", "stamped"])
    }

    func testTwoConversationsWithTheSameMomentKeepTheirIdOrder() throws {
        let bot = try bot(active: "a", tasks: [
            try task("b", title: "B", createdAt: 4),
            try task("c", title: "C", createdAt: 4),
            try task("a", title: "Active", createdAt: 9),
        ])
        XCTAssertEqual(MacThreadList.otherThreads(of: bot).map(\.threadId), ["b", "c"])
    }

    func testABotWithOneConversationOrNoneListsNothing() throws {
        let only = try bot(active: "a", tasks: [try task("a", title: "Only", createdAt: 1)])
        let none = try bot(active: "a", tasks: [])
        XCTAssertTrue(MacThreadList.otherThreads(of: only).isEmpty)
        XCTAssertTrue(MacThreadList.otherThreads(of: none).isEmpty)
    }

    func testTheListDoesNotChangeTheBot() throws {
        let bot = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 1),
            try task("b", title: "B", createdAt: 2),
        ])
        _ = MacThreadList.otherThreads(of: bot)
        XCTAssertEqual(bot.threadId, "a")
        XCTAssertEqual(bot.tasks?.map(\.threadId), ["a", "b"])
    }

    // MARK: - Names

    func testAnUnnamedConversationStillReadsAsOne() throws {
        XCTAssertEqual(MacThreadList.title(try task("x", title: "  ", createdAt: 1)), "Untitled Thread")
        XCTAssertEqual(MacThreadList.title(try task("x", title: "  Launch plan  ", createdAt: 1)), "Launch plan")
    }

    // MARK: - What counts as another conversation

    func testOnlyTheActiveBotsOtherConversationsCount() throws {
        let bot = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 1),
            try task("b", title: "B", createdAt: 2),
        ])
        XCTAssertTrue(MacThreadList.isOtherThread("b", of: bot))
        XCTAssertFalse(MacThreadList.isOtherThread("a", of: bot), "the active conversation is the Main Thread row")
        XCTAssertFalse(MacThreadList.isOtherThread("elsewhere", of: bot), "another bot's conversation is not shown")
        XCTAssertFalse(MacThreadList.isOtherThread(nil, of: bot))
        XCTAssertFalse(MacThreadList.isOtherThread("b", of: nil))
    }

    // MARK: - What the roster still lists

    func testTheActiveConversationAndTheListedOnesCountAsListed() throws {
        let bot = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 1),
            try task("b", title: "B", createdAt: 2),
        ])
        XCTAssertTrue(MacThreadList.lists("a", of: bot))
        XCTAssertTrue(MacThreadList.lists("b", of: bot))
    }

    func testAConversationTheRosterNoLongerNamesIsNotListed() throws {
        let before = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 1),
            try task("b", title: "B", createdAt: 2),
        ])
        let after = try bot(active: "a", tasks: [try task("a", title: "Active", createdAt: 1)])
        XCTAssertTrue(MacThreadList.lists("b", of: before))
        XCTAssertFalse(MacThreadList.lists("b", of: after), "a removed conversation takes the window back")
    }

    func testABotWithNoOtherConversationsListsOnlyItsActiveOne() throws {
        let bot = try bot(active: "a", tasks: [])
        XCTAssertTrue(MacThreadList.lists("a", of: bot))
        XCTAssertFalse(MacThreadList.lists("b", of: bot))
    }

    // MARK: - The conversation a bot gained

    func testTheConversationABotGainedIsTheOneToShow() throws {
        let before = try bot(active: "a", tasks: [
            try task("a", title: "Active", createdAt: 1),
            try task("b", title: "B", createdAt: 2),
        ])
        let after = try bot(active: "c", tasks: [
            try task("a", title: "Active", createdAt: 1),
            try task("b", title: "B", createdAt: 2),
            try task("c", title: "New", createdAt: 3),
        ])
        XCTAssertEqual(MacThreadList.addedThread(before: before, after: after)?.threadId, "c")
    }

    func testABotThatGainedNothingHasNothingToShow() throws {
        let bot = try bot(active: "a", tasks: [try task("a", title: "Active", createdAt: 1)])
        XCTAssertNil(MacThreadList.addedThread(before: bot, after: bot))
    }

    func testTheMainConversationOfABotThatHadNoListedOnesIsNotTheGain() throws {
        let before = try bot(active: "a", tasks: [])
        let after = try bot(active: "b", tasks: [
            try task("a", title: "Main", createdAt: 1),
            try task("b", title: "New", createdAt: 2),
        ])
        XCTAssertEqual(MacThreadList.addedThread(before: before, after: after)?.threadId, "b")
    }

    // MARK: - When a page is read

    func testAHeldPageOrOneBeingReadNeedsNothing() {
        XCTAssertFalse(MacThreadList.pageNeedsReading(pinnedHere: true, loaded: true, inFlight: false))
        XCTAssertFalse(MacThreadList.pageNeedsReading(pinnedHere: true, loaded: false, inFlight: true))
        XCTAssertFalse(MacThreadList.pageNeedsReading(pinnedHere: true, loaded: true, inFlight: true))
    }

    func testAFailedPageAndAPinUnderAnotherBotAreReadAgain() {
        XCTAssertTrue(MacThreadList.pageNeedsReading(pinnedHere: true, loaded: false, inFlight: false), "a failed first page is retried")
        XCTAssertTrue(MacThreadList.pageNeedsReading(pinnedHere: false, loaded: true, inFlight: false), "a pin under another bot does not count")
        XCTAssertTrue(MacThreadList.pageNeedsReading(pinnedHere: false, loaded: false, inFlight: false))
    }

    // MARK: - Where a send goes from another conversation

    func testAWorkingBotQueuesTheMessageInTheConversationOnScreen() {
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: true, busy: true), .perContext)
    }

    func testAnIdleBotMakesTheConversationActiveFirst() {
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: true, busy: false), .switchThenSend)
    }

    func testTheNativeEngineKeepsAnotherConversationReadOnly() {
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: false, busy: true), .readOnly)
        XCTAssertEqual(MacThreadList.sendRoute(hasHarness: false, busy: false), .readOnly)
    }
}
