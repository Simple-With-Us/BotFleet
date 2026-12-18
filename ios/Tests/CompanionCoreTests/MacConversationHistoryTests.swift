import Foundation
import Testing
@testable import CompanionCore

struct MacConversationHistoryTests {
    private let generation = UUID()

    @Test func repeatedVisitsAndSelectionEchoesPreserveForwardHistory() {
        let first = target("first")
        let second = target("second")
        let third = target("third")
        var history = MacConversationHistory()
        history.visit(first)
        history.visit(second)
        history.visit(second)
        history.visit(third)

        #expect(history.destination(.back, from: third, allowing: { _ in true }) == second)
        let back = history.move(.back, from: third, allowing: { _ in true })
        #expect(back == second)
        history.visit(second)
        #expect(history.destination(.back, from: second, allowing: { _ in true }) == first)

        let forward = history.move(.forward, from: second, allowing: { _ in true })
        #expect(forward == third)
        history.visit(third)
        #expect(history.destination(.forward, from: third, allowing: { _ in true }) == nil)
        #expect(history.destination(.back, from: third, allowing: { _ in true }) == second)
    }

    @Test func visitingFromTheMiddleReplacesTheForwardBranch() {
        let first = target("first")
        let discarded = target("discarded")
        let replacement = target("replacement")
        var history = MacConversationHistory()
        history.visit(first)
        history.visit(discarded)
        let back = history.move(.back, from: discarded, allowing: { _ in true })
        #expect(back == first)

        history.visit(replacement)
        let returnToFirst = history.move(.back, from: replacement, allowing: { _ in true })
        #expect(returnToFirst == first)
        #expect(history.destination(.forward, from: first, allowing: { _ in true }) == replacement)
    }

    @Test func bothDirectionsSkipDisallowedConversations() {
        let first = target("first")
        let disallowed = target("disallowed", destination: .room("room"))
        let last = target("last")
        var history = MacConversationHistory()
        history.visit(first)
        history.visit(disallowed)
        history.visit(last)

        #expect(history.destination(.back, from: last, allowing: { $0 != disallowed }) == first)
        let back = history.move(.back, from: last, allowing: { $0 != disallowed })
        #expect(back == first)
        #expect(history.destination(.forward, from: first, allowing: { $0 != disallowed }) == last)
        let refused = history.move(.forward, from: first, allowing: { _ in false })
        #expect(refused == nil)
        let forward = history.move(.forward, from: first, allowing: { $0 != disallowed })
        #expect(forward == last)
    }

    @Test func limitRetainsOnlyTheNewestEntries() {
        let first = target("first")
        let second = target("second")
        let third = target("third")
        var history = MacConversationHistory(limit: 2)
        history.visit(first)
        history.visit(second)
        history.visit(third)

        let back = history.move(.back, from: third, allowing: { _ in true })
        #expect(back == second)
        #expect(history.destination(.back, from: second, allowing: { _ in true }) == nil)
        #expect(history.destination(.forward, from: second, allowing: { _ in true }) == third)
    }

    @Test func generationHostAndNilEachClearHistory() throws {
        let first = target("first")
        let second = target("second")
        let nextGeneration = UUID()
        let reconnectedFirst = target("first", generation: nextGeneration)
        let reconnectedSecond = target("second", generation: nextGeneration)
        let remoteOrigin = try #require(URL(string: "https://server.example.test"))
        let server = MacComposerHost.server(recordID: "record", hostID: "host", origin: remoteOrigin)
        let serverFirst = target("first", host: server, generation: nextGeneration)
        let serverSecond = target("second", host: server, generation: nextGeneration)
        var history = MacConversationHistory()
        history.visit(first)
        history.visit(second)

        history.visit(reconnectedSecond)
        #expect(history.destination(.back, from: reconnectedSecond, allowing: { _ in true }) == nil)
        history.visit(reconnectedFirst)
        #expect(history.destination(.back, from: reconnectedFirst, allowing: { _ in true }) == reconnectedSecond)

        history.visit(serverFirst)
        #expect(history.destination(.back, from: serverFirst, allowing: { _ in true }) == nil)
        history.visit(serverSecond)
        #expect(history.destination(.back, from: serverSecond, allowing: { _ in true }) == serverFirst)

        history.visit(nil)
        #expect(history.destination(.back, from: serverSecond, allowing: { _ in true }) == nil)
        history.visit(serverSecond)
        #expect(history.destination(.back, from: serverSecond, allowing: { _ in true }) == nil)
    }

    @Test func ownerAndThreadAreComparedByTheirExactBytes() {
        let decomposed = "Cafe\u{301}"
        let composed = "Café"
        let first = target(decomposed, destination: .bot(decomposed))
        let changedOwnerBytes = target(decomposed, destination: .bot(composed))
        let changedThreadBytes = target(composed, destination: .bot(composed))
        let changedOwnerKind = target(composed, destination: .room(composed))
        var history = MacConversationHistory()
        history.visit(first)
        history.visit(changedOwnerBytes)
        history.visit(changedThreadBytes)
        history.visit(changedOwnerKind)

        let bot = history.move(.back, from: changedOwnerKind, allowing: { _ in true })
        #expect(bot == changedThreadBytes)
        let originalThread = history.move(.back, from: changedThreadBytes, allowing: { _ in true })
        #expect(originalThread == changedOwnerBytes)
        let originalOwner = history.move(.back, from: changedOwnerBytes, allowing: { _ in true })
        #expect(originalOwner == first)
    }

    @Test func emptySidebarSelectionPreservesHistoryOnlyForTheCurrentConnection() {
        let first = target("first")
        let second = target("second")
        var history = MacConversationHistory()
        history.visit(first)
        history.visit(second)
        history.update(.init(host: .nativeThisMac, generation: generation, target: nil))
        history.update(.init(host: .nativeThisMac, generation: generation, target: second))
        #expect(history.destination(.back, from: second, allowing: { _ in true }) == first)

        history.update(.init(host: .nativeThisMac, generation: UUID(), target: nil))
        history.visit(second)
        #expect(history.destination(.back, from: second, allowing: { _ in true }) == nil)
        history.visit(first)
        history.update(nil)
        history.visit(first)
        #expect(history.destination(.back, from: first, allowing: { _ in true }) == nil)
    }

    @Test func connectionAndHistoryUseIdenticalOpaqueServerIDs() {
        let origin = HostRecord.thisMac.origin.url
        let host = MacComposerHost.server(recordID: "Café", hostID: "Café", origin: origin)
        let otherRecord = MacComposerHost.server(recordID: "Cafe\u{301}", hostID: "Café", origin: origin)
        let otherHost = MacComposerHost.server(recordID: "Café", hostID: "Cafe\u{301}", origin: origin)
        #expect(Set([host, otherRecord, otherHost]).count == 3)
        for different in [otherRecord, otherHost] {
            var history = MacConversationHistory()
            let first = target("first", host: host)
            let second = target("second", host: host)
            history.visit(first)
            history.visit(second)
            #expect(history.destination(.back, from: target("second", host: different), allowing: { _ in true }) == nil)
            history.update(.init(host: different, generation: generation, target: nil))
            history.visit(second)
            #expect(history.destination(.back, from: second, allowing: { _ in true }) == nil)
        }
    }

    @Test func repeatedStepsUseTheLiveCursorBeforeTheNextSelectionNotification() {
        var history = MacConversationHistory()
        let first = target("first"), second = target("second"), third = target("third")
        history.visit(first)
        history.visit(second)
        history.visit(third)
        let step = history.move(.back, from: third, allowing: { _ in true })
        #expect(step == second)
        let next = history.move(.back, from: second, allowing: { _ in true })
        #expect(next == first)
        history.update(.init(host: .nativeThisMac, generation: generation, target: first))
        #expect(history.destination(.forward, from: first, allowing: { _ in true }) == second)
    }

    @Test func staleCurrentCannotReadOrMoveTheCursor() {
        let first = target("first")
        let second = target("second")
        let third = target("third")
        var history = MacConversationHistory()
        history.visit(first)
        history.visit(second)
        history.visit(third)

        #expect(history.destination(.back, from: second, allowing: { _ in true }) == nil)
        let staleMove = history.move(.back, from: second, allowing: { _ in true })
        #expect(staleMove == nil)
        #expect(history.destination(.back, from: third, allowing: { _ in true }) == second)
    }

    @Test func oneRosterRefreshSuppliesBothDirectionsForTheCurrentGeneration() throws {
        let earlier = target("earlier")
        let current = target("current")
        let later = target("later", destination: .room("room"))
        var history = MacConversationHistory()
        for entry in [earlier, current, later] { history.visit(entry) }
        let moved = history.move(.back, from: later, allowing: { _ in true })
        #expect(moved == current)

        let bots = [try bot("bot", primary: "current", tasks: ["current", "earlier"])]
        let rooms = [room("room", primary: "later", tasks: ["later"])]
        let eligible = history.eligibleDestinations(from: current, bots: bots, rooms: rooms, validThreadID: ConversationImage.isRouteID)
        #expect(history.destination(.back, from: current, allowing: eligible.contains) == earlier)
        #expect(history.destination(.forward, from: current, allowing: eligible.contains) == later)
        #expect(eligible.contains(current))

        let reconnected = target("current", generation: UUID())
        let stale = history.eligibleDestinations(from: reconnected, bots: bots, rooms: rooms, validThreadID: ConversationImage.isRouteID)
        #expect(stale.isEmpty)
    }

    @Test func inaccessibleOrAmbiguousRosterEntriesAreExcluded() throws {
        let current = target("current")
        let blocked = [
            target("hidden-thread", destination: .bot("hidden")),
            target("duplicate-bot-thread", destination: .bot("duplicate-bot")),
            target("duplicate-room-thread", destination: .room("duplicate-room")),
            target("shared-thread", destination: .bot("colliding-bot")),
            target("shared-thread", destination: .room("colliding-room")),
            target("duplicate-task"),
            target("duplicate-primary", destination: .bot("duplicate-primary")),
            target("room-task", destination: .room("secondary-room")),
            target("secondary-collision"),
            target("hidden-collision"),
        ]
        var history = MacConversationHistory()
        for entry in blocked + [current] { history.visit(entry) }
        let bots = try [
            bot("bot", primary: "current", tasks: ["duplicate-task", "duplicate-task", "secondary-collision", "hidden-collision"]),
            bot("hidden", primary: "hidden-thread", tasks: ["hidden-collision"], hidden: true),
            bot("duplicate-bot", primary: "duplicate-bot-thread"),
            bot("duplicate-bot", primary: "unvisited-bot-thread"),
            bot("colliding-bot", primary: "shared-thread"),
            bot("duplicate-primary", primary: "duplicate-primary", tasks: ["duplicate-primary", "duplicate-primary"]),
        ]
        let rooms = [
            room("duplicate-room", primary: "duplicate-room-thread"),
            room("duplicate-room", primary: "unvisited-room-thread"),
            room("colliding-room", primary: "shared-thread"),
            room("secondary-room", primary: "unvisited-primary", tasks: ["room-task", "secondary-collision"]),
        ]
        let eligible = history.eligibleDestinations(from: current, bots: bots, rooms: rooms, validThreadID: ConversationImage.isRouteID)
        #expect(eligible == Set([current]))
        #expect(history.destination(.back, from: current, allowing: eligible.contains) == nil)
    }

    @Test func eligibilityRequiresAnAcceptedThreadIDAndExactThreadBytes() throws {
        let composed = "Café"
        let decomposed = "Cafe\u{301}"
        let earlier = target(composed)
        let invalid = target("invalid/path")
        let current = target("current")
        var history = MacConversationHistory()
        for entry in [earlier, invalid, current] { history.visit(entry) }

        let wrongBytes = [try bot("bot", primary: "current", tasks: [decomposed])]
        let exactBytes = [try bot("bot", primary: "current", tasks: [composed])]
        let mismatched = history.eligibleDestinations(from: current, bots: wrongBytes, rooms: [], validThreadID: { _ in true })
        #expect(mismatched == Set([current]))
        #expect(history.destination(.back, from: current, allowing: mismatched.contains) == nil)
        let matched = history.eligibleDestinations(from: current, bots: exactBytes, rooms: [], validThreadID: { _ in true })
        #expect(history.destination(.back, from: current, allowing: matched.contains) == earlier)

        let reported = [try bot("bot", primary: "current", tasks: ["invalid/path"])]
        let accepted = history.eligibleDestinations(from: current, bots: reported, rooms: [], validThreadID: ConversationImage.isRouteID)
        #expect(accepted == Set([current]))
    }

    private func bot(_ id: String, primary: String, tasks: [String] = [], hidden: Bool = false) throws -> Bot {
        let json = #"{"id":"bot","threadId":"thread","name":"Bot","title":"","description":"","notifications":false,"color":"","unread":false,"modelSelection":{"instanceId":"native","model":"test"},"createdAt":0}"#
        var bot = try JSONDecoder().decode(Bot.self, from: Data(json.utf8))
        bot.id = id
        bot.threadId = primary
        bot.hidden = hidden
        bot.tasks = tasks.map { BotTask(threadId: $0, title: $0, createdAt: 0) }
        return bot
    }

    private func room(_ id: String, primary: String, tasks: [String] = []) -> Room {
        Room(id: id, threadId: primary, name: "Team", memberIds: [], defaultResponder: .init(kind: "mentions"),
             bulletin: "", unread: false, createdAt: 0, tasks: tasks.map { BotTask(threadId: $0, title: $0, createdAt: 0) })
    }

    private func target(
        _ threadID: String, destination: MacComposerDestination = .bot("bot"),
        host: MacComposerHost = .nativeThisMac, generation: UUID? = nil
    ) -> MacComposerTarget {
        MacComposerTarget(generation: generation ?? self.generation, address: .init(
            host: host, destination: destination, threadId: threadID
        ))
    }
}
