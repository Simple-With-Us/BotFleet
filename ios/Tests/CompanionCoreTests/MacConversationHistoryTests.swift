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

    private func target(
        _ threadID: String, destination: MacComposerDestination = .bot("bot"),
        host: MacComposerHost = .nativeThisMac, generation: UUID? = nil
    ) -> MacComposerTarget {
        MacComposerTarget(generation: generation ?? self.generation, address: .init(
            host: host, destination: destination, threadId: threadID
        ))
    }
}
