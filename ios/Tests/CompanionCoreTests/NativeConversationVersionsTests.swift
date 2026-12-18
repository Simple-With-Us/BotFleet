import Foundation
import Testing
@testable import CompanionCore

struct NativeConversationVersionsTests {
    @Test("Imported versions keep their own ancestry and omit later chronological sends")
    func importedVersions() async throws {
        let database = try await store()
        try await database.insertMessagesBatch([
            row("root", role: "user"),
            row("step", at: 2, text: #"{"id":"step","at":2,"role":"bot","kind":"text","text":"Earlier reply","parentId":"root"}"#),
            row("saved", at: 3, leaf: "saved", metadata: #"{"parentId":"step"}"#),
            row("alternate", at: 4, metadata: #"{"parentId":"step"}"#),
            row("nested", at: 5, metadata: #"{"parentId":"alternate"}"#),
            row("other", at: 5, metadata: #"{"parentId":"alternate"}"#),
            row("native", at: 6),
        ])

        let history = try await NativeConversationVersions.load(database: database, for: target())
        #expect(history.versions.map(\.id) == [bytes("saved"), bytes("nested"), bytes("other")])
        #expect(history.versions.filter(\.isSaved).map(\.id) == [bytes("saved")])
        let saved = try #require(history.versions.first)
        let lines = history.messages(for: saved)
        #expect(lines.map(\.id) == [bytes("root"), bytes("step"), bytes("saved")])
        #expect(lines.map(\.text) == ["root", "Earlier reply", "saved"])
        #expect(lines.map(\.role) == [.user, .bot, .bot])
        let nestedPath = history.versions.first { $0.id == bytes("nested") }
        let nested = try #require(nestedPath)
        #expect(history.messages(for: nested).map(\.id) == [bytes("root"), bytes("step"), bytes("alternate"), bytes("nested")])

        let reopened = try await NativeConversationVersions.load(database: database, for: target())
        #expect(reopened.messages(for: saved).isEmpty)
    }

    @Test("Versions ignore cycles, missing or foreign ancestry, and pending queue rows")
    func invalidPaths() async throws {
        let database = try await store()
        let decomposed = "cafe\u{0301}"
        try await database.insertMessagesBatch([
            row("root", metadata: #"{"parentId":null}"#),
            row("caf\u{00E9}", at: 2, metadata: #"{"parentId":"root"}"#),
            row(decomposed, at: 2, metadata: #"{"parentId":"root"}"#),
            row("orphan", metadata: #"{"parentId":"gone"}"#),
            row("broken-parent", metadata: #"{"parentId":3}"#),
            row("broken-child", metadata: #"{"parentId":"broken-parent"}"#),
            row("cycle-a", metadata: #"{"parentId":"cycle-b"}"#),
            row("cycle-b", metadata: #"{"parentId":"cycle-a"}"#),
            row("foreign", thread: "thread-b", metadata: #"{"parentId":null}"#),
            row("cross-thread", metadata: #"{"parentId":"foreign"}"#),
            row("pending", metadata: #"{"parentId":"root","queued":true}"#),
            row("queued-entry", metadata: #"{"parentId":"root","queueId":"queued-entry"}"#),
        ])
        let history = try await NativeConversationVersions.load(database: database, for: target())
        #expect(history.versions.map(\.id) == [bytes(decomposed), bytes("caf\u{00E9}")])
        #expect(history.versions.allSatisfy { !($0.isSaved) })
    }

    @Test("Root versions require recorded lineage and ambiguous saved markers have no label")
    func rootVersions() async throws {
        let database = try await store()
        try await database.insertMessagesBatch([row("plain-a"), row("plain-b", at: 2)])
        let linear = try await NativeConversationVersions.load(database: database, for: target())
        #expect(linear.versions.isEmpty)

        try await database.insertMessagesBatch([
            row("root-a", at: 3, leaf: "root-a", metadata: #"{"parentId":null}"#),
            row("root-b", at: 4, leaf: "root-b", metadata: #"{"parentId":null}"#),
        ])
        let branched = try await NativeConversationVersions.load(database: database, for: target())
        #expect(branched.versions.map(\.id) == [bytes("root-b"), bytes("root-a")])
        #expect(branched.versions.allSatisfy { !($0.isSaved) })
    }

    @Test("Version browsing exposes redacted display text and static event labels")
    func readableLines() async throws {
        let database = try await store()
        let syntheticSecret = String(repeating: "k", count: 28)
        let prompt = "<attached-file path=\"/private/example.txt\" />\n\napi_key=\(syntheticSecret)"
        try await database.insertMessagesBatch([
            row("root", role: "user", text: prompt, metadata: #"{"parentId":null}"#),
            row("tool", kind: "activity", text: "Raw tool data", metadata: #"{"parentId":"root"}"#),
            row("options", kind: "options", text: "Raw approval payload", metadata: #"{"parentId":"tool"}"#),
            row("screen", kind: "screen", text: "Raw capture bytes", metadata: #"{"parentId":"options"}"#),
            row("audio", text: "Raw recording transcript", leaf: "audio", metadata: #"{"parentId":"screen","recording":{}}"#),
            row("alternate", text: "<attached-file broken>", metadata: #"{"parentId":"root"}"#),
        ])
        let history = try await NativeConversationVersions.load(database: database, for: target())
        let selected = history.versions.first { $0.isSaved }
        let saved = try #require(selected)
        let text = history.messages(for: saved).map(\.text)
        #expect(text.first?.contains("redacted") == true)
        #expect(text.first?.contains("[file attachment]") == true)
        #expect(text.first?.contains(syntheticSecret) == false)
        #expect(text.first?.contains("/private/") == false)
        #expect(Array(text.dropFirst()) == ["[Tool Activity]", "[Approval or Options]", "[Screen Capture]", "[Audio Recording]"])
        #expect(history.versions.last?.preview == "[Attachment]")
    }

    @Test("Version reads require the exact native bot owner and bound the database snapshot")
    func scopeAndLimits() async throws {
        let database = try await store()
        try await database.insertMessagesBatch([row("root", text: "Loaded text"), row("tail", at: 2)])
        for invalid in [target(.bot("bot-b")), target(.room("bot-a")), target(host: .thisMac(origin: URL(fileURLWithPath: "/")))] {
            await #expect(throws: NativeConversationTranscriptExport.ExportError.self) {
                try await NativeConversationVersions.load(database: database, for: invalid)
            }
        }
        let snapshot = try await database.companionTranscriptExportSnapshot(
            threadId: "thread-a", includeMessages: true, expectedOwner: .bot("bot-a"), maximumRecords: 1
        )
        #expect(snapshot?.records.map(\.id) == ["root"])
        await #expect(throws: NativeConversationTranscriptExport.ExportError.self) {
            try await database.companionTranscriptExportSnapshot(
                threadId: "thread-a", includeMessages: true, expectedOwner: .bot("bot-a"), maximumBytes: 1
            )
        }
    }

    private func store() async throws -> DatabaseService {
        let database = try DatabaseService(path: ":memory:")
        for suffix in ["a", "b"] {
            let bot = "bot-\(suffix)"
            let thread = "thread-\(suffix)"
            let json = ##"{"id":"\##(bot)","threadId":"\##(thread)","name":"Fixture","title":"Assistant","description":"","notifications":false,"color":"#332255","unread":false,"modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1}"##
            try await database.upsertBot(.init(id: bot, name: "Fixture", threadId: thread, createdAt: 1, rawJSON: json))
            try await database.upsertThread(.init(id: thread, title: "Fixture", botId: bot))
        }
        return database
    }

    private func target(_ destination: MacComposerDestination = .bot("bot-a"), host: MacComposerHost = .nativeThisMac) -> MacComposerTarget {
        .init(generation: UUID(), address: .init(host: host, destination: destination, threadId: "thread-a"))
    }

    private func row(
        _ id: String, thread: String = "thread-a", role: String = "assistant", kind: String = "text",
        at: Double = 1, text: String? = nil, leaf: String? = nil, metadata: String? = nil
    ) -> MessageRecord {
        .init(id: id, threadId: thread, role: role, kind: kind, content: text ?? id,
              createdAt: at, activeLeafId: leaf, metadataJSON: metadata)
    }

    private func bytes(_ id: String) -> Data { Data(id.utf8) }
}
