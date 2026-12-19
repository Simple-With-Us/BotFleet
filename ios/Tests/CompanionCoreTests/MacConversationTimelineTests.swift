#if os(macOS)
import Foundation
import Testing
@testable import CompanionCore

struct MacConversationTimelineTests {
    @Test("Hosted inputs, overlapping tools, and usage from the turn completion")
    func hostedTimeline() throws {
        let page = try page([
            event("turn-end", "turn.completed", "09", ["ok": true, "usage": ["input": 18]]),
            event("turn-start", "turn.started", "01"),
            event("open-a", "item.started", "02", ["itemType": "tool", "itemId": "a", "title": "Read"]),
            event("open-b", "item.started", "03", ["itemType": "tool", "itemId": "b", "title": "Search"]),
            event("close-b", "item.completed", "04", ["itemType": "tool", "itemId": "b", "ok": false]),
            event("close-a", "item.completed", "06", ["itemType": "tool", "itemId": "a", "ok": true]),
            event("thinking", "item.updated", "07", ["itemType": "reasoning", "text": "Hidden thought"]),
            event("thinking-more", "item.updated", "07", ["itemType": "reasoning", "text": "Hidden continuation"]),
            event("usage", "thread.token-usage.updated", "07", ["input": 100, "output": 200]),
            event("reply", "item.completed", "08", ["itemType": "assistant_text", "text": "Here is the result."]),
        ], diskCount: 90)
        let messages = [
            Message(id: "user", role: .user, kind: .text, at: 0, text: "Find the result."),
            Message(id: "system", role: .system, kind: .text, at: 1, text: "Scheduled input"),
            Message(id: "queued", role: .user, kind: .text, at: 2, text: "Waiting", queued: true),
            Message(id: "reply", role: .bot, kind: .text, at: 3, text: "Here is the result."),
        ]
        let result = MacConversationTimeline(messages: messages, page: page, isWorking: false)
        #expect(!result.incomplete)
        #expect(result.steps.map(\.kind) == [.input, .context, .turn, .tool, .tool, .reasoning, .reply])
        let turn = try #require(result.steps.first { $0.kind == .turn })
        #expect(turn.durationMs == 8_000)
        #expect(turn.inputTokens == 18)
        #expect(turn.outputTokens == nil)
        let tools = result.steps.filter { $0.kind == .tool }
        #expect(tools.map(\.durationMs) == [4_000, 1_000])
        #expect(tools.map(\.status) == [.done, .failed])
        #expect(tools.map(\.itemID) == ["a", "b"])
        let reasoning = try #require(result.steps.first { $0.kind == .reasoning })
        #expect(reasoning.detail.isEmpty)
        #expect(reasoning.durationMs == nil)
        #expect(reasoning.itemID == nil)
    }

    @Test("Ambiguous shared IDs preserve occurrences and disable timing and item details")
    func ambiguousIDs() throws {
        let page = try page([
            event("start", "turn.started", "01"),
            event("duplicate", "item.started", "02", ["itemType": "tool", "itemId": "x", "title": "One"]),
            event("duplicate", "item.started", "03", ["itemType": "tool", "itemId": "x", "title": "Two"]),
            event("end-one", "item.completed", "04", ["itemType": "tool", "itemId": "x", "ok": true]),
            event("end-two", "item.completed", "05", ["itemType": "tool", "itemId": "x", "ok": false]),
            event("turn-end", "turn.completed", "06", ["ok": true]),
        ])
        let result = MacConversationTimeline(messages: [], page: page, isWorking: false)
        let tools = result.steps.filter { $0.kind == .tool }
        #expect(result.incomplete)
        #expect(tools.count == 4)
        #expect(Set(tools.map(\.id)).count == 4)
        #expect(tools.allSatisfy { $0.durationMs == nil && $0.itemID == nil })
        #expect(tools.map(\.status) == [.unknown, .unknown, .done, .failed])
    }

    @Test("An overlapping turn ID cannot scope its tool timing or details")
    func overlappingTurnID() throws {
        let page = try page([
            event("turn-one", "turn.started", "01"),
            event("open", "item.started", "02", ["itemType": "tool", "itemId": "a"]),
            event("turn-two", "turn.started", "03"),
            event("close", "item.completed", "04", ["itemType": "tool", "itemId": "a", "ok": true]),
            event("turn-end", "turn.completed", "05", ["ok": false]),
            event("error", "runtime.error", "06", ["message": "Runtime failed."]),
        ])
        let result = MacConversationTimeline(messages: [], page: page, isWorking: true)
        #expect(result.incomplete)
        #expect(result.steps.map(\.status) == [.unknown, .unknown, .unknown, .done, .failed, .failed])
        #expect(result.steps.allSatisfy { $0.durationMs == nil && $0.itemID == nil })
    }

    @Test("Item identifiers compare by UTF-8 bytes")
    func byteExactPairing() throws {
        let composed = "caf\u{00E9}"
        let decomposed = "cafe\u{0301}"
        let page = try page([
            event("start", "turn.started", "01"),
            event("one", "item.started", "02", ["itemType": "tool", "itemId": composed]),
            event("two", "item.started", "03", ["itemType": "tool", "itemId": decomposed]),
            event("one-end", "item.completed", "04", ["itemType": "tool", "itemId": composed, "ok": true]),
            event("two-end", "item.completed", "07", ["itemType": "tool", "itemId": decomposed, "ok": false]),
        ])
        let result = MacConversationTimeline(messages: [], page: page, isWorking: true)
        let tools = result.steps.filter { $0.kind == .tool }
        #expect(tools.map(\.durationMs) == [2_000, 4_000])
        #expect(tools.compactMap(\.itemID).map { Array($0.utf8) } == [Array(composed.utf8), Array(decomposed.utf8)])
    }

    @Test("A cut page keeps unpaired outcomes and reports only the current open turn as running")
    func unfinishedTurns() throws {
        let page = try page([
            event("orphan", "item.completed", "01", ["itemType": "tool", "itemId": "a", "ok": true, "turnId": "earlier"]),
            event("old", "turn.started", "02", ["turnId": "old"]),
            event("old-tool", "item.started", "03", ["itemType": "tool", "itemId": "b", "turnId": "old"]),
            event("current", "turn.started", "04"),
            event("current-tool", "item.started", "05", ["itemType": "tool", "itemId": "b"]),
        ], older: true)
        let result = MacConversationTimeline(messages: [], page: page, isWorking: true)
        #expect(result.incomplete)
        #expect(result.steps.map(\.status) == [.done, .unknown, .unknown, .running, .running])
        #expect(result.steps.allSatisfy { $0.durationMs == nil })
    }

    @Test("Native timeline uses transcript content and keeps activity payloads private")
    func nativeTimeline() throws {
        var reply = Message(id: "reply", role: .bot, kind: .text, at: 8_000, text: "Reply text")
        reply.replyTimingMetadata = try #require(NativeReplyTiming(
            elapsedMS: 6_000, firstTextMS: 3_000, attempts: 1, reportedInputTokens: 500, reportedOutputTokens: 600
        ))
        let messages = [
            Message(
                id: "tool", role: .bot, kind: .activity, at: 4_000,
                tool: ToolActivity(name: "Read", ok: true, spoken: "Raw provider payload",
                                   target: "/private/path", detail: "Opaque payload", durationMs: 42, itemId: "private")
            ),
            Message(
                id: "input", role: .user, kind: .text, at: 1_000,
                text: #"See this <attached-file path="/private/path">"#
            ),
            reply,
        ]
        let result = MacConversationTimeline(messages: messages, page: nil, isWorking: false)
        #expect(!result.incomplete)
        #expect(result.steps.map(\.kind) == [.input, .tool, .reply])
        #expect(result.steps.map(\.detail) == ["See this [File Attachment]", "", "Reply text"])
        #expect(result.steps.map(\.durationMs) == [nil, 42, 6_000])
        #expect(result.steps.allSatisfy { $0.inputTokens == nil && $0.outputTokens == nil })
        #expect(result.steps.allSatisfy { $0.itemID == nil && $0.turnID == nil })
    }

    private func event(_ id: String, _ type: String, _ second: String, _ fields: [String: Any] = [:]) -> [String: Any] {
        let at = "2026-01-15T12:00:\(second).125Z"
        let data = fields.merging([
            "eventId": id, "threadId": "thread", "turnId": "turn", "type": type, "createdAt": at,
        ]) { given, _ in given }
        return ["kind": "runtime", "at": at, "data": data]
    }

    private func page(_ entries: [[String: Any]], older: Bool = false, diskCount: Int? = nil) throws -> MacStepPage {
        let data = try JSONSerialization.data(withJSONObject: [
            "entries": entries, "total": ["runtime": diskCount ?? entries.count, "native": 0], "older": older,
        ])
        return try JSONDecoder().decode(MacStepPage.self, from: data)
    }
}
#endif
