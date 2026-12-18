import Foundation
import Testing
@testable import CompanionCore

struct MessageDispatchSelectionTests {
    @Test("A mixed transcript preserves the recorded dispatch and tolerates invalid receipts")
    func mixedTranscript() throws {
        let json = #"""
        [
          {"id":"reply","role":"bot","kind":"text","at":1,"text":"Answer",
           "modelSelection":{"instanceId":"secondary-instance","model":"reasoning-latest","extra":false}},
          {"id":"old","role":"bot","kind":"text","at":2,"text":"Older answer"},
          {"id":"null","role":"bot","kind":"text","at":3,"modelSelection":null},
          {"id":"type","role":"bot","kind":"text","at":4,"modelSelection":[]},
          {"id":"field","role":"bot","kind":"text","at":5,"modelSelection":{"instanceId":4,"model":"other"}},
          {"id":"missing","role":"bot","kind":"text","at":6,"modelSelection":{"model":"other"}},
          {"id":"blank","role":"bot","kind":"text","at":7,"modelSelection":{"instanceId":"secondary-instance","model":"  "}},
          {"id":"user","role":"user","kind":"text","at":8,"modelSelection":{"instanceId":"secondary-instance","model":"other"}},
          {"id":"system","role":"system","kind":"text","at":9,"modelSelection":{"instanceId":"secondary-instance","model":"other"}},
          {"id":"tool","role":"bot","kind":"activity","at":10,"modelSelection":{"instanceId":"secondary-instance","model":"other"}}
        ]
        """#
        let decoder = JSONDecoder()
        let messages = try decoder.decode([Message].self, from: Data(json.utf8))
        #expect(messages.map(\.id) == ["reply", "old", "null", "type", "field", "missing", "blank", "user", "system", "tool"])
        #expect(messages[0].dispatchedModel?.model == "reasoning-latest")
        #expect(messages[0].dispatchedModel?.instanceId == "secondary-instance")
        #expect(messages[1].text == "Older answer")
        #expect(messages.dropFirst().allSatisfy { $0.dispatchedModel == nil })
        #expect(messages[1...6].allSatisfy { $0.modelSelection == nil })

        let roundTrip = try decoder.decode([Message].self, from: JSONEncoder().encode(messages))
        #expect(roundTrip == messages)
    }

    @Test("Native transcript conversion reads the per-row metadata and leaves incomplete history unlabelled")
    func nativeTranscript() throws {
        let row = MessageRecord(
            id: "reply", threadId: "thread", role: "assistant", kind: "text",
            content: "Answer", createdAt: 42, model: "different-column-model",
            metadataJSON: #"{"modelSelection":{"instanceId":"secondary-instance","model":"fallback-model"}}"#
        )
        let message = try #require(NativeDesktopFleetSource.message(from: row))
        #expect(message.dispatchedModel?.model == "fallback-model")
        #expect(message.dispatchedModel?.instanceId == "secondary-instance")

        let modelOnly = MessageRecord(
            id: "old", threadId: "thread", role: "assistant", kind: "text",
            content: "Older answer", createdAt: 43, model: "unattributed-model"
        )
        let oldMessage = try #require(NativeDesktopFleetSource.message(from: modelOnly))
        #expect(oldMessage.text == "Older answer")
        #expect(oldMessage.dispatchedModel == nil)
    }
}
