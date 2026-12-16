import Foundation
import Testing
@testable import CompanionCore

struct MacComposerCommandsTests {
    @Test func onlyOffersSupportedActions() {
        let review = MacComposerCommand.available(canCreate: false, canFind: false, canAsk: false, canReview: true)
        #expect(review == [.reviewSkills])
        #expect(review.first?.matches("/REF") == true)
        #expect(review.first?.alias == "/refine")
        #expect(MacComposerCommand.available(canCreate: true, canFind: true, canAsk: false) == [.newConversation, .find])
        #expect(MacComposerCommand.available(canCreate: false, canFind: true, canAsk: true) == [.find, .sideQuestion])
        #expect(MacComposerCommand.available(canCreate: false, canFind: true, canAsk: false) == [.find])
        #expect(MacComposerCommand.available(canCreate: false, canFind: false, canAsk: false).isEmpty)
    }

    @Test func searchIsSeparateFromOrdinaryDraftsAndSideQuestionArgs() {
        for draft in ["Review /new tomorrow", "/btw why is that?", "/tmp/file", "/新", "/find\nmore", " /find"] {
            #expect(MacComposerCommand.searchSeed(from: draft).isEmpty)
        }
        #expect(MacComposerCommand.searchSeed(from: "/") == "/")
        #expect(MacComposerCommand.searchSeed(from: "/BT") == "/BT")
        #expect(MacComposerCommand.sideQuestion.matches("/BT"))
        #expect(MacComposerCommand.sideQuestion.matches("Side Question"))
        #expect(!MacComposerCommand.newConversation.matches("/BT"))
        #expect(!MacComposerCommand.find.matches("/find in"))
    }

    @Test func aReconnectedHostRetainedThreadOrRoomCannotReuseTheCapturedScope() {
        let generation = UUID()
        let original = MacComposerCommandScope(generation: generation, destination: .bot, ownerID: "a", threadID: "one")
        #expect(original == MacComposerCommandScope(generation: generation, destination: .bot, ownerID: "a", threadID: "one"))
        #expect(original != MacComposerCommandScope(generation: UUID(), destination: .bot, ownerID: "a", threadID: "one"))
        #expect(original != MacComposerCommandScope(generation: generation, destination: .bot, ownerID: "a", threadID: "two"))
        #expect(original != MacComposerCommandScope(generation: generation, destination: .bot, ownerID: "b", threadID: "one"))
        #expect(original != MacComposerCommandScope(generation: generation, destination: .room, ownerID: "a", threadID: "one"))
        #expect(MacComposerCommandScope(generation: generation, destination: .bot, ownerID: "a", threadID: "café") !=
            MacComposerCommandScope(generation: generation, destination: .bot, ownerID: "a", threadID: "cafe\u{301}"))
    }

    @Test func skillsComeFromTheEnabledIndexAndOnlyUseValidNameSegments() throws {
        let response = try JSONDecoder().decode(SkillsResponse.self, from: Data(#"""
        {
            "skills": [
                {"name":"write-notes","enabled":true},
                {"name":"read-notes","enabled":true},
                {"name":"read-notes","enabled":true},
                {"name":"disabled","enabled":false},
                {"name":"over-budget","enabled":true},
                {"name":"../config","enabled":true},
                {"name":"double--hyphen","enabled":true}
            ],
            "notIndexed": ["over-budget"]
        }
        """#.utf8))
        #expect(MacComposerCommand.indexedSkills(response).map(\.name) == ["read-notes", "write-notes"])
    }
}
