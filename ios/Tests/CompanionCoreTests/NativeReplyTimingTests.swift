import Foundation
import Testing
@testable import CompanionCore

struct NativeReplyTimingTests {
    @Test
    func acpWindowOccupancyIsNeverReportedAsInputTokens() async {
        let input = TurnInput(threadId: "timing", botId: "fixture", prompt: "Hello")
        let fixture = EngineReplayFixture(
            id: "acp-usage-occupancy", family: .dsh, title: "Context occupancy only", input: input,
            expectedSpawnSpec: AcpProcessRunner.buildSpawnSpec(harnessKind: .dsh, input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"protocolVersion":1}"#),
                .onClientRequest(method: "session/new", replyResultJSON: #"{"sessionId":"usage-test"}"#),
                .onClientRequest(
                    method: "session/prompt",
                    notificationsBeforeReply: [
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"usage-test","update":{"sessionUpdate":"usage_update","used":8192,"size":128000}}}"#,
                        #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"usage-test","update":{"sessionUpdate":"agent_message_chunk","content":{"text":"Hello"}}}}"#
                    ],
                    replyResultJSON: #"{"stopReason":"end_turn","usage":{"outputTokens":3}}"#
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: "usage-test"),
                .textDelta("Hello"),
                .completed(stopReason: "end_turn", inputTokens: nil, outputTokens: 3)
            ]
        )
        let outcome = await EngineReplayCatalog.measure(fixture)
        #expect(outcome.passed, "\(outcome.failureReason ?? "Unmatched replay")")
    }

    @Test
    func nativeRowProjectsTimingIntoThePhoneTranscript() throws {
        let row = MessageRecord(
            id: "reply", threadId: "thread", role: "assistant", content: "Answer", createdAt: 42,
            metadataJSON: #"{"parentId":"prompt","replyTiming":{"elapsedMS":2000,"firstTextMS":600,"attempts":2,"reportedInputTokens":210,"reportedOutputTokens":26}}"#
        )
        let message = try #require(NativeDesktopFleetSource.message(from: row))
        let timing = try #require(message.replyTiming)
        #expect(message.parentId == "prompt")
        #expect(timing.elapsedMS == 2000)
        #expect(timing.firstTextMS == 600)
        #expect(timing.attempts == 2)
        #expect(timing.reportedInputTokens == 210)
        #expect(timing.reportedOutputTokens == 26)

        let wire = try JSONEncoder().encode([message])
        let objects = try #require(JSONSerialization.jsonObject(with: wire) as? [[String: Any]])
        #expect(objects.first?["replyTiming"] != nil)
        let phone = try JSONDecoder().decode([Message].self, from: wire)
        #expect(phone.first?.replyTiming == timing)
        #expect(phone == [message])
    }

    @Test
    func mixedTranscriptKeepsRowsWithMissingOrUnusableTiming() throws {
        let json = #"""
        [
          {"id":"old","role":"bot","kind":"text","at":1,"text":"Older answer"},
          {"id":"null","role":"bot","kind":"text","at":2,"text":"Answer","replyTiming":null},
          {"id":"wrong-key","role":"bot","kind":"text","at":3,"text":"Answer","replyTimingMetadata":{"elapsedMS":30,"attempts":1}},
          {"id":"type","role":"bot","kind":"text","at":4,"text":"Answer","replyTiming":[]},
          {"id":"elapsed","role":"bot","kind":"text","at":5,"text":"Answer","replyTiming":{"elapsedMS":-1,"attempts":1}},
          {"id":"attempts","role":"bot","kind":"text","at":6,"text":"Answer","replyTiming":{"elapsedMS":30,"attempts":0}},
          {"id":"first-text","role":"bot","kind":"text","at":7,"text":"Answer","replyTiming":{"elapsedMS":30,"firstTextMS":31,"attempts":1}},
          {"id":"field","role":"bot","kind":"text","at":8,"text":"Answer","replyTiming":{"elapsedMS":"30","attempts":1}},
          {"id":"user","role":"user","kind":"text","at":9,"text":"Prompt","replyTiming":{"elapsedMS":30,"attempts":1}},
          {"id":"system","role":"system","kind":"text","at":10,"text":"Automation","replyTiming":{"elapsedMS":30,"attempts":1}},
          {"id":"activity","role":"bot","kind":"activity","at":11,"text":"Activity","replyTiming":{"elapsedMS":30,"attempts":1}},
          {"id":"queued","role":"bot","kind":"text","at":12,"text":"Pending","queued":true,"replyTiming":{"elapsedMS":30,"attempts":1}},
          {"id":"empty","role":"bot","kind":"text","at":13,"text":" ","replyTiming":{"elapsedMS":30,"attempts":1}}
        ]
        """#
        let messages = try JSONDecoder().decode([Message].self, from: Data(json.utf8))
        #expect(messages.map(\.id) == [
            "old", "null", "wrong-key", "type", "elapsed", "attempts", "first-text", "field",
            "user", "system", "activity", "queued", "empty",
        ])
        #expect(messages.first?.text == "Older answer")
        #expect(messages.allSatisfy { $0.replyTiming == nil })
    }

    @Test
    func nativeRowDropsInvalidTokenSnapshotsIndependently() throws {
        let row = MessageRecord(
            id: "reply", threadId: "thread", role: "assistant", content: "Answer", createdAt: 42,
            metadataJSON: #"{"replyTiming":{"elapsedMS":0,"attempts":1,"reportedInputTokens":-1,"reportedOutputTokens":0}}"#
        )
        let message = try #require(NativeDesktopFleetSource.message(from: row))
        let timing = try #require(message.replyTiming)
        #expect(timing.elapsedMS == 0)
        #expect(timing.firstTextMS == nil)
        #expect(timing.reportedInputTokens == nil)
        #expect(timing.reportedOutputTokens == 0)

        let json = #"{"elapsedMS":30,"attempts":1,"reportedInputTokens":11,"reportedOutputTokens":true}"#
        let decoded = try JSONDecoder().decode(NativeReplyTiming.self, from: Data(json.utf8))
        #expect(decoded.reportedInputTokens == 11)
        #expect(decoded.reportedOutputTokens == nil)
    }
}
