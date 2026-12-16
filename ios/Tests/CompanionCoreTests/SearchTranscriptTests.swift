import Foundation
import Testing
@testable import CompanionCore

struct SearchTranscriptTests {
    @Test func onlyTheOriginalPairingAndExactUnambiguousOwnerCanOpen() throws {
        let bot = try fixtureBot(id: "fixture", active: "active", retained: "retained\u{00E9}")
        var state = CompanionState()
        state.apply(.bot(bot))
        let threadID = try #require(bot.tasks?.first?.threadId)
        let found = hit(threadID: threadID, botID: bot.id)
        let landing = SearchTranscript(hit: found, pairingID: "original")

        #expect(landing.owner(in: state, pairingID: "other-pairing") == nil)
        #expect(landing.owner(in: state, pairingID: nil) == nil)
        guard case .bot(let retained) = landing.owner(in: state, pairingID: "original")
        else { Issue.record("The retained conversation was not resolved"); return }
        #expect(retained.id == bot.id)
        #expect(!landing.canScrollInPlace(in: state, owner: .bot(retained)))
        #expect(state.bot(bot.id)?.threadId == "active")

        var forged = found
        forged.threadId = "retainede\u{0301}"
        #expect(SearchTranscript(hit: forged, pairingID: "original").owner(in: state, pairingID: "original") == nil)
        forged = found
        forged.groupId = "second-owner"
        #expect(SearchTranscript(hit: forged, pairingID: "original").owner(in: state, pairingID: "original") == nil)
        state.apply(.bot(try fixtureBot(id: "different-bot", active: threadID, retained: "other")))
        #expect(landing.owner(in: state, pairingID: "original") == nil)
    }

    @Test func offPathOlderAndPinnedContextLeaveTheLiveTranscriptUntouched() throws {
        let bot = try fixtureBot(id: "fixture", active: "active", retained: "retained")
        var state = CompanionState()
        state.apply(.bot(bot))
        let row = Message(id: "message", role: .bot, kind: .text, at: 1)
        let active = hit(threadID: bot.threadId, botID: bot.id)
        let landing = SearchTranscript(hit: active, pairingID: "original")
        #expect(landing.containsAnchor(in: [row]))
        #expect(!landing.canScrollInPlace(in: state, owner: .bot(bot)))

        state.merge(.init(messages: [row], hasMore: true), intoThread: bot.threadId)
        #expect(landing.canScrollInPlace(in: state, owner: .bot(bot)))
        var offPath = active
        offPath.onActivePath = false
        #expect(!SearchTranscript(hit: offPath, pairingID: "original").canScrollInPlace(in: state, owner: .bot(bot)))

        state.viewThread(botId: bot.id, threadId: "retained")
        #expect(!landing.canScrollInPlace(in: state, owner: .bot(bot)))
        #expect(state.hasMore[bot.threadId] == true)
        #expect(state.transcript(forThread: bot.threadId) == [row])
        #expect(state.bot(bot.id)?.threadId == "active")
        #expect(state.viewingThreadId(forBotId: bot.id) == "retained")
    }

    @Test func aCachedResultLosesItsOwnerWhenTheRosterDeletesTheBot() throws {
        let bot = try fixtureBot(id: "fixture", active: "active", retained: "retained")
        var state = CompanionState()
        state.apply(.bot(bot))
        let cached = SearchTranscript(hit: hit(threadID: "retained", botID: bot.id), pairingID: "original")
        #expect(cached.owner(in: state, pairingID: "original") != nil)
        state.apply(.botDeleted(botId: bot.id))
        #expect(cached.owner(in: state, pairingID: "original") == nil)
    }

    @Test func aCanonicalIDCollisionCanPreviewButCannotScrollTheLiveTranscript() throws {
        let bot = try fixtureBot(id: "fixture", active: "active", retained: "retained")
        var state = CompanionState()
        state.apply(.bot(bot))
        var found = hit(threadID: bot.threadId, botID: bot.id)
        found.messageId = "message-\u{00E9}"
        let exact = Message(id: found.messageId, role: .bot, kind: .text, at: 2)
        let lookalike = Message(id: "message-e\u{0301}", role: .bot, kind: .text, at: 1)
        let landing = SearchTranscript(hit: found, pairingID: "original")
        #expect(exact.id == lookalike.id)
        #expect(Data(exact.id.utf8) != Data(lookalike.id.utf8))
        #expect(!landing.containsAnchor(in: [lookalike]))
        #expect(landing.containsAnchor(in: [lookalike, exact]))
        #expect(!landing.hasUnambiguousScrollAnchor(in: [lookalike, exact]))

        state.messages[bot.threadId] = [lookalike, exact]
        #expect(!landing.canScrollInPlace(in: state, owner: .bot(bot)))
        state.messages[bot.threadId] = [exact]
        #expect(landing.canScrollInPlace(in: state, owner: .bot(bot)))
    }

    private func fixtureBot(id: String, active: String, retained: String) throws -> Bot {
        let json = """
        {"id":"\(id)","threadId":"\(active)","name":"Fixture","title":"Assistant","description":"",
        "notifications":false,"color":"#3366ff","unread":false,"createdAt":1,
        "modelSelection":{"instanceId":"fixture","model":"fixture"},
        "tasks":[{"threadId":"\(retained)","title":"Retained","createdAt":1}]}
        """
        return try JSONDecoder().decode(Bot.self, from: Data(json.utf8))
    }

    private func hit(threadID: String, botID: String) -> SearchHit {
        SearchHit(
            threadId: threadID, messageId: "message", at: 1, role: .bot, kind: .text,
            snippet: "fixture", matchStart: 0, matchLength: 7, botId: botID, name: "Fixture", onActivePath: true
        )
    }
}
