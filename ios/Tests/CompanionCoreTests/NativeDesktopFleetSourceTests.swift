import Foundation
import Testing
@testable import CompanionCore

@Suite("The window's fleet from the native store (BF-2705)")
struct NativeDesktopFleetSourceTests {
    @Test("A stored bot decodes as the harness's Bot with its transcript in order")
    func snapshotReadsBotAndTranscript() async throws {
        let database = try await makeStore()
        try await database.insertMessage(record("m2", role: "assistant", content: "hi there", at: 11))
        try await database.insertMessage(record("m1", role: "user", content: "hello", at: 10))

        let snapshot = try await NativeDesktopFleetSource(database: database).snapshot()

        #expect(snapshot.skipped.isEmpty)
        #expect(snapshot.fleet.bots.map(\.id) == ["bot-a"])
        #expect(snapshot.fleet.groups.isEmpty)
        let bot = try #require(snapshot.fleet.bots.first)
        #expect(bot.name == "Ava")
        #expect(bot.threadId == "thread-a")
        #expect(bot.hasMore == false)
        let messages = try #require(bot.messages)
        #expect(messages.map(\.text) == ["hello", "hi there"])
        #expect(messages.map(\.role) == [.user, .bot])
        #expect(messages.first?.at == 10_000)
        #expect(messages.allSatisfy { $0.kind == .text })
    }

    @Test("The snapshot retains owned task metadata and strips stale or foreign references")
    func snapshotReconcilesOwnedTasks() async throws {
        let database = try await makeStore()
        let rawJSON = #"""
        {"id":"bot-a","threadId":"thread-a","name":"Ava","title":"Assistant","description":"",
        "notifications":false,"color":"#3366ff","unread":false,
        "modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1,
        "tasks":[
          {"threadId":"thread-legacy","title":"Saved Title","createdAt":2000,"lastActivity":4000,
           "snoozedUntil":0,"modelSelection":{"instanceId":"claude","model":"opus"}},
          {"threadId":"thread-foreign","title":"Another bot's task","createdAt":3000},
          {"threadId":"thread-missing","title":"Removed task","createdAt":4000}
        ]}
        """#
        try await database.upsertBot(StoredBotRecord(id: "bot-a", name: "Ava", createdAt: 1, rawJSON: rawJSON))
        for thread in [
            ThreadRecord(id: "thread-legacy", title: "Legacy", botId: "bot-a", createdAt: 2, updatedAt: 3),
            ThreadRecord(id: "thread-foreign", title: "Foreign", botId: "bot-b", createdAt: 3, updatedAt: 3),
            ThreadRecord(id: "thread-native", title: "Native", botId: "bot-a", createdAt: 4, updatedAt: 5)
        ] {
            try await database.upsertThread(thread)
        }

        let snapshot = try await NativeDesktopFleetSource(database: database).snapshot()
        let bot = try #require(snapshot.fleet.bots.first)
        #expect(bot.threadId == "thread-a")
        let tasks = try #require(bot.tasks)
        #expect(tasks.map(\.threadId) == ["thread-native", "thread-legacy"])
        #expect(tasks.first?.title == "Native")
        #expect(tasks.first?.lastActivity == 5000)
        let legacy = try #require(tasks.first { $0.threadId == "thread-legacy" })
        #expect(legacy.title == "Saved Title")
        #expect(legacy.lastActivity == 4000)
        #expect(legacy.snoozedUntil == 0)
        #expect(legacy.modelSelection?.model == "opus")
    }

    @Test("Archive updates only owned task metadata and keeps unknown stored fields")
    func archivePreservesRawMetadataAndChecksOwnership() async throws {
        let database = try await makeStore()
        let task: [String: Any] = [
            "threadId": "thread-a", "title": "Saved Title", "createdAt": 1000,
            "supportsThreadArchive": true, "futureTaskField": ["mode": "fixture"]
        ]
        var raw = try #require(try JSONSerialization.jsonObject(
            with: Data(Self.botJSON(id: "bot-a", threadId: "thread-a").utf8)
        ) as? [String: Any])
        raw["futureBotField"] = ["owner": "fixture"]
        raw["tasks"] = [task, ["threadId": "foreign", "title": "Foreign", "createdAt": 2000]]
        let original = String(decoding: try JSONSerialization.data(withJSONObject: raw), as: UTF8.self)
        try await database.upsertBot(.init(id: "bot-a", name: "Ava", threadId: "thread-a", createdAt: 1, rawJSON: original))
        try await database.upsertThread(.init(id: "foreign", title: "Foreign", botId: "bot-b", createdAt: 2, updatedAt: 2))
        let source = NativeDesktopFleetSource(database: database)
        let before = try #require(try await source.botSummary(id: "bot-a"))
        #expect(before.tasks?.first?.supportsThreadArchive == nil)

        for invalid in ["foreign", "missing", "thread-a\0foreign"] {
            await #expect(throws: NativeDesktopThreadArchiveError.unavailable) {
                _ = try await database.setDesktopThreadArchived(
                    botId: "bot-a", threadId: invalid, expectedArchivedAt: nil, archived: true
                )
            }
        }
        #expect(try await database.loadBot(id: "bot-a")?.rawJSON == original)

        let archived = try await database.setDesktopThreadArchived(
            botId: "bot-a", threadId: "thread-a", expectedArchivedAt: nil, archived: true,
            now: Date(timeIntervalSince1970: 42)
        )
        #expect(archived.archivedAt == 42_000)
        #expect(archived.title == "Saved Title")
        let record = try #require(try await database.loadBot(id: "bot-a"))
        let saved = try #require(try JSONSerialization.jsonObject(with: Data(record.rawJSON.utf8)) as? [String: Any])
        let savedTasks = try #require(saved["tasks"] as? [[String: Any]])
        #expect(saved["futureBotField"] as? [String: String] == ["owner": "fixture"])
        #expect(savedTasks.first?["futureTaskField"] as? [String: String] == ["mode": "fixture"])
        #expect(savedTasks.first?["supportsThreadArchive"] as? Bool == true)
        #expect(savedTasks.last?["archivedAt"] == nil)

        raw["tasks"] = [task, task]
        let duplicate = String(decoding: try JSONSerialization.data(withJSONObject: raw), as: UTF8.self)
        try await database.upsertBot(.init(id: "bot-a", name: "Ava", threadId: "thread-a", createdAt: 1, rawJSON: duplicate))
        await #expect(throws: NativeDesktopThreadArchiveError.unavailable) {
            _ = try await database.setDesktopThreadArchived(
                botId: "bot-a", threadId: "thread-a", expectedArchivedAt: nil, archived: true
            )
        }
        #expect(try await database.loadBot(id: "bot-a")?.rawJSON == duplicate)
    }

    @Test("A long thread opens on its newest page and says older messages exist")
    func longThreadShowsNewestPage() async throws {
        let database = try await makeStore()
        let total = NativeDesktopFleetSource.pageSize + 5
        for index in 0..<total {
            try await database.insertMessage(record(
                String(format: "m%03d", index), role: "user", content: "line \(index)", at: Double(index + 1)
            ))
        }

        let source = NativeDesktopFleetSource(database: database)
        let bot = try #require(try await source.snapshot().fleet.bots.first)
        let messages = try #require(bot.messages)

        #expect(messages.count == NativeDesktopFleetSource.pageSize)
        #expect(messages.first?.text == "line 5")
        #expect(messages.last?.text == "line \(total - 1)")
        #expect(bot.hasMore == true)
        // The settled hook reads the same newest page, so a just-stored reply is in it.
        let settled = await source.settledFrames(threadId: "thread-a")
        if case let .message(_, last)? = settled.last {
            #expect(last.text == "line \(total - 1)")
        } else {
            Issue.record("expected the newest message last")
        }
    }

    @Test("The newest page from the store is oldest-first with an exact older-messages flag")
    func recentMessagesPage() async throws {
        let database = try await makeStore()
        for index in 0..<3 {
            try await database.insertMessage(record("m\(index)", role: "user", content: "\(index)", at: Double(index + 1)))
        }
        let exact = try await database.loadRecentMessages(forThread: "thread-a", limit: 3)
        #expect(exact.messages.map(\.content) == ["0", "1", "2"])
        #expect(exact.hasMore == false)

        let short = try await database.loadRecentMessages(forThread: "thread-a", limit: 2)
        #expect(short.messages.map(\.content) == ["1", "2"])
        #expect(short.hasMore == true)
    }

    @Test("Older native pages keep tied messages, typed metadata and thread scope")
    func olderTranscriptPagesUseExactCursorOrder() async throws {
        let database = try await makeStore()
        let threadId = "thread-a"
        let pageSize = NativeDesktopFleetSource.pageSize
        let total = pageSize * 2 + 1
        let ids = (0..<total).map { String(format: "m%04d", $0) }
        let activityIndex = pageSize - 1
        for index in ids.indices.reversed() {
            let time = 1_700_000_000 + Double(index / 5)
            let id = ids[index]
            if index == activityIndex {
                let raw = #"{"id":"\#(id)","at":\#(Int64(time * 1000)),"role":"bot","kind":"activity","parentId":"\#(ids[index - 1])","tool":{"name":"read_file","detail":"Read fixture.txt"}}"#
                try await database.insertMessage(MessageRecord(
                    id: id, threadId: threadId, role: "bot", kind: "activity", content: raw, createdAt: time
                ))
            } else {
                try await database.insertMessage(
                    record(id, role: "user", content: "message \(index)", at: time)
                )
            }
        }
        try await database.upsertThread(ThreadRecord(id: "another-thread", title: "Another Conversation"))
        try await database.insertMessage(MessageRecord(
            id: "foreign-cursor", threadId: "another-thread", role: "user",
            content: "A later row in another conversation", createdAt: 1_700_001_000
        ))

        let source = NativeDesktopFleetSource(database: database)
        let recent = try await source.recentTranscript(threadId: threadId)
        #expect(recent.messages.map(\.id) == Array(ids.suffix(pageSize)))
        #expect(recent.hasMore)

        let cursor = try #require(recent.messages.first?.id)
        let older = try await source.olderTranscript(threadId: threadId, before: cursor)
        #expect(older.messages.map(\.id) == Array(ids[1...pageSize]))
        #expect(older.hasMore == true)
        // The page boundary falls within one timestamp, but across two IDs.
        #expect(older.messages.last?.at == recent.messages.first?.at)
        let activity = try #require(older.messages.first { $0.id == ids[activityIndex] })
        #expect(activity.kind == .activity)
        #expect(activity.text == "Read fixture.txt")
        #expect(activity.parentId == ids[activityIndex - 1])
        #expect(activity.tool?.name == "read_file")

        let olderCursor = try #require(older.messages.first?.id)
        let oldest = try await source.olderTranscript(threadId: threadId, before: olderCursor)
        #expect(oldest.messages.map(\.id) == [ids[0]])
        #expect(oldest.hasMore == false)

        let exact = try await database.loadOlderMessages(forThread: threadId, before: ids[pageSize], limit: pageSize)
        #expect(exact.messages.map(\.id) == Array(ids.prefix(pageSize)))
        #expect(!exact.hasMore)

        for invalidCursor in ["missing", "foreign-cursor", cursor + "\0suffix", ids[0]] {
            let empty = try await source.olderTranscript(threadId: threadId, before: invalidCursor)
            #expect(empty.messages.isEmpty)
            #expect(empty.hasMore == false)
        }
    }

    @Test("An exact native window keeps tied rows in order, clamps its size and rejects foreign anchors")
    func aroundTranscript() async throws {
        let database = try await makeStore()
        let source = NativeDesktopFleetSource(database: database)
        let ids = (0..<120).map { String(format: "m%03d", $0) }
        for id in ids.reversed() {
            try await database.insertMessage(record(id, role: "assistant", content: id, at: 10))
        }
        try await database.upsertThread(ThreadRecord(id: "foreign-thread", title: "Foreign"))
        try await database.insertMessage(MessageRecord(
            id: "foreign-anchor", threadId: "foreign-thread", role: "user", content: "hello", createdAt: 10
        ))

        let middle = try await source.transcript(threadId: "thread-a", around: ids[60], limit: 4)
        #expect(middle.messages.map(\.id) == Array(ids[59...62]))
        #expect(middle.messages.allSatisfy { $0.role == .bot && $0.at == 10_000 })
        #expect(middle.hasMore == true)
        let clamped = try await source.transcript(threadId: "thread-a", around: ids[60], limit: Int.max)
        #expect(clamped.messages.map(\.id) == Array(ids[11...110]))

        let first = try await source.transcript(threadId: "thread-a", around: ids[0], limit: 4)
        #expect(first.messages.map(\.id) == Array(ids.prefix(4)))
        #expect(first.hasMore == false)
        let last = try await source.transcript(threadId: "thread-a", around: ids[119], limit: 4)
        #expect(last.messages.map(\.id) == Array(ids.suffix(4)))
        #expect(last.hasMore == true)

        for anchor in ["missing", "foreign-anchor", ids[60] + "\0suffix"] {
            let page = try await source.transcript(threadId: "thread-a", around: anchor, limit: 4)
            #expect(page.messages.isEmpty)
            #expect(page.hasMore == false)
        }
    }

    @Test("Native search scopes matches to one thread and projects display text")
    func scopedTranscriptSearch() async throws {
        let database = try await makeStore()
        let source = NativeDesktopFleetSource(database: database)
        try await database.insertMessage(record("match", role: "assistant", content: "📌 catalog", at: 10))
        try await database.insertMessage(MessageRecord(
            id: "legacy", threadId: "thread-a", role: "bot", kind: "activity",
            content: #"{"id":"legacy","at":11,"role":"bot","kind":"activity","tool":{"name":"read_file","detail":"Read fixture catalog","internal":"private-keyword"}}"#,
            createdAt: 11
        ))
        try await database.upsertThread(ThreadRecord(id: "foreign-thread", title: "Foreign"))
        try await database.insertMessage(MessageRecord(
            id: "foreign-match", threadId: "foreign-thread", role: "user", content: "catalog", createdAt: 10
        ))

        let hits = try await source.search("catalog", inThread: "thread-a", limit: 10)
        #expect(Set(hits.map(\.messageId)) == Set(["match", "legacy"]))
        #expect(hits.allSatisfy { $0.threadId == "thread-a" && $0.role == .bot })
        let text = try #require(hits.first { $0.messageId == "match" })
        #expect(text.snippet == "📌 catalog")
        #expect(text.matchStart == 3)
        #expect(text.matchLength == 7)
        #expect(text.kind == .text)
        let legacy = try #require(hits.first { $0.messageId == "legacy" })
        #expect(legacy.snippet == "Read fixture catalog")
        #expect(legacy.kind == .activity)
        let metadataOnly = try await source.search("private-keyword", inThread: "thread-a", limit: 10)
        #expect(metadataOnly.isEmpty)
        let invalidScope = try await source.search("catalog", inThread: "thread-a\0foreign", limit: 10)
        #expect(invalidScope.isEmpty)
    }

    @Test("Legacy search rechecks all FTS prefixes on visible text and retains Unicode highlighting")
    func legacySearchPrefixAndMetadata() async throws {
        let database = try await makeStore()
        let source = NativeDesktopFleetSource(database: database)
        try await database.insertMessage(record(
            "all-visible", role: "assistant",
            content: #"{"id":"all-visible","at":10,"role":"bot","kind":"text","text":"📌 Read the fixture catalog"}"#, at: 10
        ))
        try await database.insertMessage(record(
            "partly-visible", role: "assistant",
            content: #"{"id":"partly-visible","at":11,"role":"bot","kind":"text","text":"📌 L’été, catalogued under works","from":{"id":"metadata","name":"read"}}"#, at: 11
        ))

        let rawHits = try await database.search(query: "cata rea", inThread: "thread-a")
        #expect(Set(rawHits.map(\.id)) == Set(["all-visible", "partly-visible"]))
        let hits = try await source.search("cata rea", inThread: "thread-a", limit: 10)
        #expect(hits.map(\.messageId) == ["all-visible"])
        let hit = try #require(hits.first)
        #expect(hit.snippet == "📌 Read the fixture catalog")
        #expect(hit.matchStart == 3)
        #expect(hit.matchLength == 4)

        let unicode = try await source.search("cata l'ete", inThread: "thread-a", limit: 10)
        #expect(unicode.map(\.messageId) == ["partly-visible"])
        #expect(unicode.first?.snippet == "📌 L’été, catalogued under works")
        #expect(unicode.first?.matchStart == 3)
    }

    @Test("Native search fills the visible limit after a full metadata-only candidate page")
    func legacyMetadataDoesNotConsumeResultLimit() async throws {
        let database = try await makeStore()
        let source = NativeDesktopFleetSource(database: database)
        for index in 1...45 {
            let id = "metadata-\(index)"
            try await database.insertMessage(record(
                id, role: "assistant",
                content: #"{"id":"\#(id)","at":\#(index),"role":"bot","kind":"text","text":"Hidden","indexOnly":"needle needle needle needle"}"#,
                at: Double(index)
            ))
        }
        let body = "needle " + String(repeating: "words ", count: 50)
        for id in ["visible-first", "visible-second"] {
            try await database.insertMessage(record(id, role: "assistant", content: body, at: 50))
        }
        try await database.upsertThread(ThreadRecord(id: "foreign-thread", title: "Foreign"))
        try await database.insertMessage(MessageRecord(
            id: "foreign-first", threadId: "foreign-thread", role: "user", content: "needle needle", createdAt: 1
        ))

        let raw = try await database.search(query: "needle", inThread: "thread-a", limit: 32)
        #expect(raw.count == 32)
        #expect(raw.allSatisfy { $0.id.hasPrefix("metadata-") })
        let visible = try await source.search("needle", inThread: "thread-a", limit: 2)
        #expect(visible.map(\.messageId) == ["visible-first", "visible-second"])
        let repeated = try await source.search("needle", inThread: "thread-a", limit: 3)
        #expect(repeated.map(\.messageId) == ["visible-first", "visible-second"])
    }

    @Test("A record that does not decode as a bot is named, not shown")
    func undecodableBotSkipped() async throws {
        let database = try await makeStore()
        try await database.upsertBot(StoredBotRecord(id: "bot-b", name: "Broken", createdAt: 1, rawJSON: "{}"))

        let snapshot = try await NativeDesktopFleetSource(database: database).snapshot()

        #expect(snapshot.fleet.bots.map(\.id) == ["bot-a"])
        #expect(snapshot.skipped.map(\.botId) == ["bot-b"])
    }

    @Test("A record that names another bot's id is named, not shown")
    func mismatchedIdSkipped() async throws {
        let database = try await makeStore()
        try await database.upsertBot(StoredBotRecord(
            id: "bot-c", name: "Mismatch", createdAt: 1, rawJSON: Self.botJSON(id: "bot-z", threadId: "thread-c")
        ))

        let snapshot = try await NativeDesktopFleetSource(database: database).snapshot()

        #expect(snapshot.fleet.bots.map(\.id) == ["bot-a"])
        #expect(snapshot.skipped.map(\.botId) == ["bot-c"])
    }

    @Test("Legacy rooms can display only the transcript identified by both stored records")
    func snapshotRejectsMismatchedLegacyRoomThread() async throws {
        let database = try await makeStore()
        try await database.insertMessage(record("bot-private", role: "user", content: "Bot transcript", at: 11))
        let good = Room(
            id: "room-good", threadId: "thread-room", name: "Room", memberIds: ["bot-a"],
            defaultResponder: .init(kind: "mentions"), bulletin: "", unread: false, createdAt: 1
        )
        try await database.upsertThread(ThreadRecord(id: good.threadId, title: good.name))
        try await database.insertMessage(MessageRecord(
            id: "room-post", threadId: good.threadId, role: "user", content: "Room transcript", createdAt: 10
        ))
        let encoder = JSONEncoder()
        try await database.upsertRoom(StoredRoomRecord(
            id: good.id, name: good.name, threadId: good.threadId, createdAt: 1,
            rawJSON: String(decoding: try encoder.encode(good), as: UTF8.self)
        ))
        var mismatched = good
        mismatched.id = "room-mismatched"
        try await database.upsertRoom(StoredRoomRecord(
            id: mismatched.id, name: mismatched.name, threadId: "thread-a", createdAt: 2,
            rawJSON: String(decoding: try encoder.encode(mismatched), as: UTF8.self)
        ))

        let snapshot = try await NativeDesktopFleetSource(database: database).snapshot()
        #expect(snapshot.fleet.groups.map(\.id) == [good.id])
        #expect(snapshot.fleet.groups.first?.messages?.map(\.id) == ["room-post"])
        #expect(snapshot.skipped.map(\.botId) == [mismatched.id])
        #expect(snapshot.skipped.first?.subject == .room)
    }

    @Test("The snapshot hydrates CompanionState like a harness snapshot")
    func snapshotHydratesState() async throws {
        let database = try await makeStore()
        try await database.insertMessage(record("m1", role: "user", content: "hello", at: 10))

        var state = CompanionState()
        state.hydrate(try await NativeDesktopFleetSource(database: database).snapshot().fleet)

        #expect(state.bots.map(\.id) == ["bot-a"])
        #expect(state.messages["thread-a"]?.map(\.text) == ["hello"])
    }

    @Test("Settled frames land the stored reply and clear the live bubble")
    func settledFramesSettleTheReply() async throws {
        let database = try await makeStore()
        let source = NativeDesktopFleetSource(database: database)
        var state = CompanionState()
        state.hydrate(try await source.snapshot().fleet)
        for frame in NativeDesktopChatFrames.frames(for: .textDelta("hi th"), threadId: "thread-a") { state.apply(frame) }
        #expect(state.streaming["thread-a"] == "hi th")

        try await database.insertMessage(record("m1", role: "user", content: "hello", at: 10))
        try await database.insertMessage(record("m2", role: "assistant", content: "hi there", at: 11))
        for frame in await source.settledFrames(threadId: "thread-a") { state.apply(frame) }

        #expect(state.messages["thread-a"]?.map(\.text) == ["hello", "hi there"])
        #expect(state.streaming["thread-a"] == nil)
    }

    @Test("Stored roles read as the window's roles")
    func rolesMap() {
        #expect(NativeDesktopFleetSource.message(from: record("a", role: "user", content: "x", at: 1))?.role == .user)
        #expect(NativeDesktopFleetSource.message(from: record("b", role: "assistant", content: "x", at: 1))?.role == .bot)
        #expect(NativeDesktopFleetSource.message(from: record("c", role: "system", content: "x", at: 1))?.role == .system)
        #expect(NativeDesktopFleetSource.message(from: record("d", role: "tool", content: "x", at: 1))?.role == .bot)
    }

    @Test("An empty stored kind reads as text")
    func emptyKindReadsAsText() {
        let blank = MessageRecord(id: "k", threadId: "thread-a", role: "assistant", kind: " ", content: "x", createdAt: 1, model: nil)
        #expect(NativeDesktopFleetSource.message(from: blank)?.kind == .text)
    }

    @Test("Old imported activity reads as a typed row without rewriting the store")
    func oldImportedActivityHydrates() async throws {
        let database = try await makeStore()
        let content = #"{"id":"event","at":1700000000125,"role":"bot","kind":"activity","parentId":"question","tool":{"name":"read_file","ok":true,"spoken":"reading a file","kind":"read","detail":"Read fixture.txt","itemId":"step-a","turnId":"turn-a","durationMs":23},"audio":"an unsupported field shape"}"#
        let stored = MessageRecord(
            id: "event", threadId: "thread-a", role: "bot", kind: "activity", content: content,
            createdAt: 1_700_000_000.125, activeLeafId: "event"
        )
        try await database.insertMessage(stored)

        let source = NativeDesktopFleetSource(database: database)
        let snapshot = try await source.snapshot()
        let event = try #require(snapshot.fleet.bots.first?.messages?.first)
        #expect(event.role == .bot)
        #expect(event.kind == .activity)
        #expect(event.at == 1_700_000_000_125)
        #expect(event.text == "Read fixture.txt")
        #expect(event.parentId == "question")
        #expect(event.tool?.name == "read_file")
        #expect(event.tool?.ok == true)
        #expect(event.tool?.spoken == "reading a file")
        #expect(event.tool?.detail == "Read fixture.txt")
        #expect(event.tool?.itemId == "step-a")
        #expect(event.tool?.durationMs == 23)
        #expect(event.audio == nil)
        #expect(try await database.loadAllMessages(forThread: "thread-a") == [stored])

        let settled = await source.settledFrames(threadId: "thread-a")
        if case let .message(threadId, message)? = settled.first {
            #expect(threadId == "thread-a")
            #expect(message == event)
        } else {
            Issue.record("Expected the same structured activity in the settled transcript")
        }
    }

    @Test("Stored metadata augments a row without replacing the native columns or ordinary JSON prose")
    func storedFieldsAndJSONProse() throws {
        let jsonProse = #"{"id":"answer","at":1700000000125,"role":"assistant","kind":"text","text":"The JSON itself is the reply."}"#
        let prose = MessageRecord(
            id: "answer", threadId: "thread-a", role: "assistant", content: jsonProse, createdAt: 1_700_000_000.125
        )
        #expect(NativeDesktopFleetSource.message(from: prose)?.text == jsonProse)

        let jsonWithoutRowIdentity = #"{"id":"other","at":1700000000125,"role":"bot","kind":"activity","tool":{"name":"example"}}"#
        let example = MessageRecord(
            id: "example", threadId: "thread-a", role: "bot", content: jsonWithoutRowIdentity,
            createdAt: 1_700_000_000.125
        )
        #expect(NativeDesktopFleetSource.message(from: example)?.text == jsonWithoutRowIdentity)
        #expect(NativeDesktopFleetSource.message(from: example)?.tool == nil)

        let row = MessageRecord(
            id: "notice", threadId: "thread-a", role: "system", content: "Scheduled body", createdAt: 42,
            metadataJSON: #"{"id":"wrong","at":99,"role":"user","kind":"activity","text":"wrong","parentId":"older","automationSource":"schedule","tool":{"name":"fixture"},"card":{"invalid":true}}"#
        )
        let message = try #require(NativeDesktopFleetSource.message(from: row))
        #expect(message.id == "notice")
        #expect(message.at == 42_000)
        #expect(message.role == .system)
        #expect(message.kind == .text)
        #expect(message.text == "Scheduled body")
        #expect(message.parentId == "older")
        #expect(message.automationSource == "schedule")
        #expect(message.tool?.name == "fixture")
    }

    // MARK: - Fixture

    @Test("A message the legacy store kept as JSON is read as the message it is, not as text")
    func importedFrameReadsAsItsOwnShape() async throws {
        let database = try await makeStore()
        // The legacy store keeps a tool row as one JSON object: the message
        // itself, with the tool it ran.
        let frame = """
        {"id":"m-tool","at":1793325635545,"parentId":"m-parent","role":"bot","kind":"activity",
         "tool":{"name":"read-file","ok":true,"target":"docs/plan.md","detail":"Read 42 lines",
                 "durationMs":150,"itemId":"item-1"}}
        """
        try await database.insertMessage(
            MessageRecord(
                id: "m-tool", threadId: "thread-a", role: "assistant", kind: "activity",
                content: frame, createdAt: 1_793_325_635.545, model: nil
            )
        )
        let spoken = """
        {"id":"m-text","at":1793325636000,"role":"bot","kind":"text","text":"The plan says so."}
        """
        try await database.insertMessage(
            MessageRecord(
                id: "m-text", threadId: "thread-a", role: "assistant", kind: "text",
                content: spoken, createdAt: 1_793_325_636.0, model: nil
            )
        )

        let snapshot = try await NativeDesktopFleetSource(database: database).snapshot()
        let bot = try #require(snapshot.fleet.bots.first)
        let messages = try #require(bot.messages)

        // The tool row shows the line the tool reported, and the JSON itself
        // is not what the window draws.
        let tool = try #require(messages.first)
        #expect(tool.kind == .activity)
        #expect(tool.text == "Read 42 lines")
        #expect(tool.tool?.name == "read-file")
        #expect(tool.tool?.target == "docs/plan.md")
        #expect(tool.parentId == "m-parent")
        // The text row shows its own text.
        let text = try #require(messages.last)
        #expect(text.kind == .text)
        #expect(text.text == "The plan says so.")
    }

    private func makeStore() async throws -> DatabaseService {
        let database = try DatabaseService(path: ":memory:")
        try await database.upsertBot(StoredBotRecord(
            id: "bot-a", name: "Ava", createdAt: 1, rawJSON: Self.botJSON(id: "bot-a", threadId: "thread-a")
        ))
        try await database.upsertThread(
            ThreadRecord(id: "thread-a", title: "Ava", botId: "bot-a", createdAt: 1, updatedAt: 1)
        )
        return database
    }

    private func record(_ id: String, role: String, content: String, at seconds: Double) -> MessageRecord {
        MessageRecord(
            id: id, threadId: "thread-a", role: role, kind: "text", content: content, createdAt: seconds, model: nil
        )
    }

    private static func botJSON(id: String, threadId: String) -> String {
        """
        {"id":"\(id)","threadId":"\(threadId)","name":"Ava","title":"Assistant","description":"",
        "notifications":false,"color":"#3366ff","unread":false,
        "modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1}
        """
    }
}
