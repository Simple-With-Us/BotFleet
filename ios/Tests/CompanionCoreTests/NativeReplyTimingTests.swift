import Foundation
import Testing
@testable import CompanionCore

struct NativeReplyTimingTests {
    @Test(arguments: [false, true])
    func codexIgnoresResumeAndOtherTurnUsage(currentUsage: Bool) async {
        let current = codexUsage(scope: #""threadId":"resumed","turnId":"new""#, input: 8, output: 2)
        let stale = codexUsage(scope: #""threadId":"resumed","turnId":"old""#)
        await verifyCodexUsage(
            afterAcknowledgement: (currentUsage ? [current] : []) + [stale],
            expectedInput: currentUsage ? 8 : nil, expectedOutput: currentUsage ? 2 : nil
        )
    }

    @Test(arguments: [
        #"{"turn":{"id":"new"}}"#,
        #"{"turnId":"new"}"#,
        #"{"turn":{"id":"new"},"turnId":"new"}"#
    ])
    func codexAcceptsThreadlessUsageForConfirmedTurn(acknowledgement: String) async {
        await verifyCodexUsage(
            acknowledgement: acknowledgement,
            afterAcknowledgement: [codexUsage(scope: #""turnId":"new""#, input: 8, output: 2)],
            expectedInput: 8, expectedOutput: 2
        )
    }

    @Test
    func codexUsesExactOpaqueThreadIDForUsage() async {
        await verifyCodexUsage(
            thread: "provider thread",
            afterAcknowledgement: [
                codexUsage(scope: #""threadId":"provider thread","turnId":"new""#, input: 8, output: 2),
                codexUsage(scope: #""threadId":"providerthread","turnId":"new""#),
                codexUsage(scope: #""threadId":"provider thread","turnId":"other""#)
            ],
            completion: #"{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"provider thread","turn":{"id":"new","status":"completed"}}}"#,
            expectedInput: 8, expectedOutput: 2
        )
    }

    @Test
    func codexRejectsUnscopedMalformedAndMismatchedUsage() async {
        await verifyCodexUsage(
            beforeAcknowledgement: [codexUsage(scope: #""turnId":"new""#)],
            afterAcknowledgement: [
                codexUsage(scope: ""),
                codexUsage(scope: #""turnId":"old""#),
                codexUsage(scope: #""threadId":"another-thread","turnId":"new""#),
                codexUsage(scope: #""threadId":null,"turnId":"new""#),
                codexUsage(scope: #""threadId":"","turnId":"new""#),
                codexUsage(scope: #""threadId":"resumed","turnId":null"#),
                codexUsage(scope: #""threadId":"resumed","turnId":42"#)
            ]
        )
    }

    @Test(arguments: [
        #"{"turn":{"id":"old"},"turnId":"new"}"#,
        #"{"turn":{"id":null},"turnId":"new"}"#,
        #"{"turnId":" "}"#
    ])
    func codexRejectsUsageWhenAcknowledgementSuppliesInvalidTurnId(acknowledgement: String) async {
        await verifyCodexUsage(
            acknowledgement: acknowledgement,
            afterAcknowledgement: [
                codexUsage(scope: #""threadId":"resumed""#),
                codexUsage(scope: #""turnId":"new""#)
            ]
        )
    }

    @Test
    func codexDoesNotInferTurnIdFromUnsolicitedFrames() async {
        await verifyCodexUsage(
            acknowledgement: "{}",
            afterAcknowledgement: [
                codexUsage(scope: #""threadId":"resumed""#, input: 8, output: 2),
                #"{"jsonrpc":"2.0","id":99,"result":{"turnId":"new"}}"#,
                #"{"jsonrpc":"2.0","method":"turn/started","params":{"threadId":"resumed","turn":{"id":"new"}}}"#,
                codexUsage(scope: #""turnId":"new""#),
                codexUsage(scope: #""threadId":"resumed","turnId":"new""#)
            ],
            expectedInput: 8, expectedOutput: 2
        )
    }

    @Test(arguments: [false, true])
    func codexCompletionUsageRequiresMatchingScope(matchingTurn: Bool) async {
        let scope = matchingTurn ? #""id":"new","# : ""
        await verifyCodexUsage(
            acknowledgement: #"{"turnId":"new"}"#,
            completion: #"{"jsonrpc":"2.0","method":"turn/completed","params":{"turn":{\#(scope)"status":"completed","usage":{"inputTokens":8,"outputTokens":2}}}}"#,
            expectedInput: matchingTurn ? 8 : nil, expectedOutput: matchingTurn ? 2 : nil
        )
    }

    private func codexUsage(scope: String, input: Int = 456, output: Int = 78) -> String {
        let fields = scope.isEmpty ? "" : "\(scope),"
        return #"{"jsonrpc":"2.0","method":"thread/tokenUsage/updated","params":{\#(fields)"tokenUsage":{"last":{"inputTokens":\#(input),"outputTokens":\#(output)}}}}"#
    }

    private func verifyCodexUsage(
        thread: String = "resumed",
        acknowledgement: String = #"{"turn":{"id":"new"}}"#,
        beforeAcknowledgement: [String] = [],
        afterAcknowledgement: [String] = [],
        completion: String = #"{"jsonrpc":"2.0","method":"turn/completed","params":{"threadId":"resumed","turn":{"id":"new","status":"completed"}}}"#,
        expectedInput: Int? = nil,
        expectedOutput: Int? = nil
    ) async {
        let input = TurnInput(threadId: "timing", botId: "fixture", prompt: "Hello", resumeSessionId: thread)
        let resume = codexUsage(scope: #""threadId":"\#(thread)""#, input: 123, output: 45)
        let fixture = EngineReplayFixture(
            id: "codex-usage-scope", family: .codex, title: "Current turn token usage", input: input,
            expectedSpawnSpec: CodexAppServerRunner.buildSpawnSpec(input: input),
            steps: [
                .onClientRequest(method: "initialize", replyResultJSON: #"{"serverInfo":{"name":"codex","version":"0.159.0"}}"#),
                .onClientRequest(
                    method: "thread/resume", notificationsBeforeReply: [resume],
                    replyResultJSON: #"{"thread":{"id":"\#(thread)"}}"#
                ),
                .onClientRequest(
                    method: "turn/start", notificationsBeforeReply: beforeAcknowledgement,
                    replyResultJSON: acknowledgement,
                    notificationsAfterReply: afterAcknowledgement + [
                        #"{"jsonrpc":"2.0","method":"item/agentMessage/delta","params":{"threadId":"\#(thread)","delta":"Hello"}}"#,
                        completion
                    ]
                )
            ],
            expectedEvents: [
                .sessionStarted(sessionId: thread),
                .textDelta("Hello"),
                .completed(stopReason: "completed", inputTokens: expectedInput, outputTokens: expectedOutput)
            ]
        )
        let outcome = await EngineReplayCatalog.measure(fixture)
        #expect(outcome.passed, "\(outcome.failureReason ?? "Unmatched replay")")
    }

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
