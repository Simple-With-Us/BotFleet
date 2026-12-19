import XCTest
@testable import CompanionCore

final class ThreadChatFactsTests: XCTestCase {
    private func usage(
        input: Int = 0,
        output: Int = 0,
        cachedInput: Int? = nil,
        costUsd: Double? = nil,
        turns: Int = 0
    ) -> TaskUsage {
        TaskUsage(input: input, output: output, cachedInput: cachedInput, costUsd: costUsd, turns: turns)
    }

    private func stats(
        turns: Int = 1,
        steps: Int = 0,
        modelMs: Double = 0,
        toolMs: Double = 0,
        ttftMsSum: Double? = nil,
        ttftSamples: Int? = nil,
        tpsTokens: Double? = nil,
        tpsMs: Double? = nil
    ) -> TaskStats {
        TaskStats(
            turns: turns,
            steps: steps,
            modelMs: modelMs,
            toolMs: toolMs,
            ttftMsSum: ttftMsSum,
            ttftSamples: ttftSamples,
            tpsTokens: tpsTokens,
            tpsMs: tpsMs
        )
    }

    private func task(usage: TaskUsage? = nil, stats: TaskStats? = nil, messageCount: Int? = nil, startedAt: Double? = nil, createdAt: Double = 0) -> BotTask {
        var task = BotTask(threadId: "t", title: "Thread", createdAt: createdAt)
        task.usage = usage
        task.stats = stats
        task.messageCount = messageCount
        task.startedAt = startedAt
        return task
    }

    func testFormatDurationMatchesTheWebChips() {
        XCTAssertEqual(ThreadChatFacts.formatDuration(850), "850ms")
        XCTAssertEqual(ThreadChatFacts.formatDuration(7_300), "7.3s")
        XCTAssertEqual(ThreadChatFacts.formatDuration(42_000), "42s")
        XCTAssertEqual(ThreadChatFacts.formatDuration(280_000), "4m40s")
        XCTAssertEqual(ThreadChatFacts.formatDuration(1_336_000), "22m16s")
        XCTAssertEqual(ThreadChatFacts.formatDuration(3_900_000), "1h05m")
        XCTAssertEqual(ThreadChatFacts.formatDuration(0), "0ms")
        XCTAssertEqual(ThreadChatFacts.formatDuration(999), "999ms")
        XCTAssertEqual(ThreadChatFacts.formatDuration(999.6), "1s")
        XCTAssertEqual(ThreadChatFacts.formatDuration(1_000), "1s")
        XCTAssertEqual(ThreadChatFacts.formatDuration(9_960), "10s")
        XCTAssertEqual(ThreadChatFacts.formatDuration(59_600), "1m00s")
        XCTAssertEqual(ThreadChatFacts.formatDuration(60_000), "1m00s")
        XCTAssertEqual(ThreadChatFacts.formatDuration(3_599_400), "59m59s")
        XCTAssertEqual(ThreadChatFacts.formatDuration(3_600_000), "1h00m")
        XCTAssertNil(ThreadChatFacts.formatDuration(nil))
        XCTAssertNil(ThreadChatFacts.formatDuration(.nan))
        XCTAssertNil(ThreadChatFacts.formatDuration(.infinity))
        XCTAssertNil(ThreadChatFacts.formatDuration(-1))
    }

    func testFormatRateNeverPrintsAFakeZero() {
        XCTAssertEqual(ThreadChatFacts.formatRate(92.4), "92 tok/s")
        XCTAssertEqual(ThreadChatFacts.formatRate(9.96), "10 tok/s")
        XCTAssertEqual(ThreadChatFacts.formatRate(4.25), "4.3 tok/s")
        XCTAssertEqual(ThreadChatFacts.formatRate(3), "3 tok/s")
        XCTAssertNil(ThreadChatFacts.formatRate(0.033))
        XCTAssertNil(ThreadChatFacts.formatRate(0.0999))
        XCTAssertEqual(ThreadChatFacts.formatRate(0.1), "0.1 tok/s")
        XCTAssertNil(ThreadChatFacts.formatRate(nil))
        XCTAssertNil(ThreadChatFacts.formatRate(0))
        XCTAssertNil(ThreadChatFacts.formatRate(-3))
        let slow = ThreadChatFacts.deriveSessionStats(stats(turns: 1, tpsTokens: 10, tpsMs: 300_000), usage: usage(turns: 1))
        XCTAssertNil(slow?.rate)
        XCTAssertFalse(slow?.rows.map(\.label).contains("Rate") ?? true)
    }

    func testSessionStatsBuildsTheChipAndLeavesUnknownRowsOut() {
        let view = ThreadChatFacts.deriveSessionStats(
            stats(turns: 2, steps: 27, modelMs: 280_000, toolMs: 1_336_000, ttftMsSum: 3_000, ttftSamples: 2, tpsTokens: 9_200, tpsMs: 100_000),
            usage: usage(turns: 2)
        )
        XCTAssertEqual(view?.turns, "2 turns")
        XCTAssertEqual(view?.steps, "27 steps")
        XCTAssertEqual(view?.rate, "92 tok/s")
        XCTAssertEqual(view?.rows.map(\.label), ["Model Time", "Tool Time", "First Output"])
        XCTAssertEqual(view?.rows.map(\.value), ["4m40s", "22m16s", "1.5s avg · 2 samples"])
        XCTAssertNil(view?.note)

        XCTAssertNil(ThreadChatFacts.deriveSessionStats(nil, usage: usage(turns: 3)))
        XCTAssertNil(ThreadChatFacts.deriveSessionStats(stats(turns: 0), usage: usage()))

        let sparse = ThreadChatFacts.deriveSessionStats(stats(turns: 1, modelMs: 6_000), usage: usage(turns: 1))
        XCTAssertEqual(sparse?.rows.map(\.value), ["6s"])
        XCTAssertNil(sparse?.steps)
        XCTAssertNil(sparse?.rate)

        let untimed = ThreadChatFacts.deriveSessionStats(
            stats(modelMs: 1_000, ttftMsSum: 500, ttftSamples: 0, tpsTokens: 100, tpsMs: 0),
            usage: usage(turns: 1)
        )
        XCTAssertEqual(untimed?.rows.map(\.label), ["Model Time"])

        let quick = ThreadChatFacts.deriveSessionStats(stats(steps: 1, modelMs: 900), usage: usage(turns: 1))
        XCTAssertEqual(quick?.rows, [ThreadChatFacts.Row(label: "Model Time", value: "900ms"), ThreadChatFacts.Row(label: "Tool Time", value: "0ms")])
        XCTAssertEqual(quick?.steps, "1 step")
        XCTAssertEqual(ThreadChatFacts.deriveSessionStats(stats(turns: 1, modelMs: 10), usage: usage(turns: 1))?.turns, "1 turn")

        let partial = ThreadChatFacts.deriveSessionStats(
            stats(turns: 2, steps: 5, modelMs: 8_000, ttftMsSum: 3_000, ttftSamples: 2),
            usage: usage(turns: 7)
        )
        XCTAssertEqual(partial?.turns, "7 turns")
        XCTAssertNil(partial?.steps)
        XCTAssertEqual(partial?.note, "Timing covers 2 of 7 turns")
        XCTAssertTrue(partial?.rows.contains(.init(label: "First Output", value: "1.5s avg · 2 samples")) ?? false)
    }

    func testFirstModelOutputShowsOnlyPartialSampleCoverage() {
        let label = "First Output"
        for (samples, value) in [(1, "750ms avg · 1 sample"), (2, "750ms avg · 2 samples")] {
            let view = ThreadChatFacts.deriveSessionStats(
                stats(turns: 3, ttftMsSum: 750 * Double(samples), ttftSamples: samples),
                usage: usage(turns: 7)
            )
            XCTAssertEqual(view?.rows, [.init(label: label, value: value)])
            XCTAssertEqual(view?.note, "Timing covers 3 of 7 turns")
        }
        for sum in [-1.0, .nan, .infinity] {
            let view = ThreadChatFacts.deriveSessionStats(stats(turns: 3, ttftMsSum: sum, ttftSamples: 1), usage: nil)
            XCTAssertEqual(view?.rows, [])
        }
    }

    func testTokenUsageOmitsWhatTheEngineDidNotReport() {
        XCTAssertEqual(ThreadChatFacts.cacheHitPercent(usage(input: 1_000, cachedInput: 910)), 91)
        XCTAssertEqual(ThreadChatFacts.cacheHitPercent(usage(input: 1_000, cachedInput: 0)), 0)
        XCTAssertEqual(ThreadChatFacts.cacheHitPercent(usage(input: 10_000, cachedInput: 9_999)), 99)
        XCTAssertEqual(ThreadChatFacts.cacheHitPercent(usage(input: 10_000, cachedInput: 10_000)), 100)
        XCTAssertNil(ThreadChatFacts.cacheHitPercent(usage(input: 1_000)))
        XCTAssertNil(ThreadChatFacts.cacheHitPercent(usage(input: 0, cachedInput: 0)))
        XCTAssertEqual(ThreadChatFacts.cacheHitPercent(usage(input: 100, cachedInput: 500)), 100)

        let full = ThreadChatFacts.deriveTokenUsage(usage(input: 600_000, output: 45_000, cachedInput: 546_000, costUsd: 1.234, turns: 4))
        XCTAssertEqual(full?.total, "645k tokens used")
        XCTAssertEqual(full?.cacheHit, "91%")
        XCTAssertEqual(full?.cost, "$1.23")
        XCTAssertEqual(full?.headline, "645k tokens")
        XCTAssertEqual(full?.rows.map(\.label), ["Uncached Input", "Cached Input", "Output"])
        XCTAssertEqual(full?.rows.map(\.value), ["54k tokens", "546k tokens", "45k tokens"])

        XCTAssertNil(ThreadChatFacts.deriveTokenUsage(nil))
        XCTAssertNil(ThreadChatFacts.deriveTokenUsage(usage(turns: 1)))

        let plain = ThreadChatFacts.deriveTokenUsage(usage(input: 12_000, output: 800, turns: 1))
        XCTAssertNil(plain?.cacheHit)
        XCTAssertEqual(plain?.rows.map(\.label), ["Input", "Output"])

        let dsh = ThreadChatFacts.deriveTokenUsage(usage(input: 5_000, output: 0, cachedInput: 0, costUsd: nil, turns: 1))
        XCTAssertEqual(dsh?.rows.map(\.label), ["Uncached Input", "Cached Input"])
        XCTAssertEqual(dsh?.cacheHit, "0%")
        XCTAssertNil(dsh?.cost)

        let free = ThreadChatFacts.deriveTokenUsage(usage(input: 100, output: 10, costUsd: 0, turns: 1))
        XCTAssertEqual(free?.cost, "$0")
        XCTAssertFalse(free?.rows.contains { $0.label == "Cost" } ?? true)

        let clamped = ThreadChatFacts.deriveTokenUsage(usage(input: 100, output: 5, cachedInput: 500, turns: 1))
        XCTAssertEqual(clamped?.cacheHit, "100%")
        XCTAssertEqual(clamped?.rows.map(\.value).prefix(2).map { $0 }, ["0 tokens", "100 tokens"])
    }

    func testStripUsesOnlyRealFieldsAndNamesTheTurn() {
        let full = ThreadChatFacts.make(
            status: ThreadChatFacts.turnLabel(streaming: true, busy: true),
            model: "claude-opus",
            engine: "Claude",
            task: task(
                usage: usage(input: 600_000, output: 45_000, cachedInput: 546_000, costUsd: 1.23, turns: 2),
                stats: stats(turns: 2, steps: 27, modelMs: 280_000, toolMs: 1_336_000, ttftMsSum: 3_000, ttftSamples: 2, tpsTokens: 9_200, tpsMs: 100_000),
                messageCount: 12,
                startedAt: 1_700_000_000_000
            ),
            startedText: "Nov 14, 4:13 PM",
            startedFullText: "Nov 14, 2023, 4:13 PM",
            contextText: "38% context"
        )
        XCTAssertEqual(full.headline, "Replying · claude-opus")
        XCTAssertEqual(full.summaryLine, "645k tokens used · 91% cache hit · $1.23 · 2 turns · 27 steps · 92 tok/s")
        XCTAssertEqual(full.factsLine, "645k tokens used · 38% context · 12 messages · 2 turns · 27 steps · 92 tok/s · $1.23 · 91% cache hit")
        XCTAssertEqual(full.context, "Started: Nov 14, 4:13 PM · 12 messages")
        XCTAssertEqual(full.sessionLine, "2 turns · 27 steps · 92 tok/s")
        XCTAssertEqual(full.sessionAccessibility, "Session Statistics: 2 turns, 27 steps, 92 tok/s")
        XCTAssertEqual(full.tokenLine, "645k tokens used · 91% cache hit · $1.23")
        XCTAssertEqual(full.tokenAccessibility, "Token Usage: 645k tokens used, cache hit 91%, cost $1.23")
        XCTAssertEqual(full.statusText, "Replying")
        XCTAssertEqual(full.modelText, "claude-opus")
        XCTAssertEqual(full.startedText, "Nov 14, 4:13 PM")
        XCTAssertTrue(full.details.contains(.init(label: "Engine", value: "Claude")))
        XCTAssertTrue(full.details.contains(.init(label: "Started", value: "Nov 14, 2023, 4:13 PM")))
        // Facts-line facts never repeat as detail rows.
        XCTAssertFalse(full.details.contains { ["Messages", "Cost", "Cache Hit", "Rate"].contains($0.label) })
        XCTAssertTrue(full.hasContent)

        let idle = ThreadChatFacts.make(
            status: ThreadChatFacts.turnLabel(streaming: false, busy: false),
            model: "gpt",
            engine: "gpt",
            task: nil,
            startedText: nil
        )
        XCTAssertEqual(idle.headline, "gpt")
        XCTAssertNil(idle.statusText)
        XCTAssertEqual(idle.modelText, "gpt")
        XCTAssertNil(idle.startedText)
        XCTAssertNil(idle.summaryLine)
        XCTAssertNil(idle.sessionLine)
        XCTAssertNil(idle.tokenLine)
        XCTAssertNil(idle.context)

        let older = ThreadChatFacts.make(status: nil, model: nil, engine: nil, task: task(usage: usage(input: 100, output: 10, turns: 1)), startedText: nil)
        XCTAssertNil(older.headline)
        XCTAssertEqual(older.summaryLine, "110 tokens used")
        XCTAssertEqual(older.factsLine, "110 tokens used")
        XCTAssertNil(older.sessionLine)
        XCTAssertEqual(older.tokenLine, "110 tokens used")
        XCTAssertFalse(older.details.contains { $0.label == "Cost" })
    }

    func testStartedDatePrefersTheFirstSpokenTime() {
        let spoken = task(startedAt: 5_000, createdAt: 1_000)
        XCTAssertEqual(ThreadChatFacts.startedDate(of: spoken), Date(timeIntervalSince1970: 5))
        let created = task(createdAt: 2_000)
        XCTAssertEqual(ThreadChatFacts.startedDate(of: created), Date(timeIntervalSince1970: 2))
        XCTAssertNil(ThreadChatFacts.startedDate(of: task()))
        XCTAssertNil(ThreadChatFacts.startedDate(of: nil))
    }

    func testDestinationDetailsUseTheDisplayedThreadConfiguration() throws {
        let bot = try JSONDecoder().decode(Bot.self, from: Data("""
        {
            "id": "b1", "threadId": "main", "name": "Scout", "title": "", "description": "",
            "notifications": true, "color": "blue", "unread": false, "createdAt": 1,
            "modelSelection": {"instanceId": "claude", "model": "sonnet"},
            "activeModelSelection": {"instanceId": "muse", "model": "running-main"},
            "tasks": [
                {"threadId": "main", "title": "Main", "createdAt": 1},
                {"threadId": "retained", "title": "Retained", "createdAt": 2,
                 "modelSelection": {"instanceId": "worker", "model": "gpt-5.5"},
                 "activeModelSelection": {"instanceId": "muse", "model": "running-retained"}},
                {"threadId": "inherited", "title": "Inherited", "createdAt": 3,
                 "activeModelSelection": {"instanceId": "muse", "model": "running-inherited"}}
            ]
        }
        """.utf8))
        let drivers = ["claude": "claude", "worker": "codex", "muse": "muse"]
        func details(_ id: String, _ sending: ThreadChatFacts.SendAvailability) -> [ThreadChatFacts.Row] {
            ThreadChatFacts.destinationDetails(
                hostName: " Build Server ", chatName: bot.name, threadID: id,
                threadTitle: ThreadChatFacts.task(in: bot.tasks, threadId: id)?.title,
                bot: bot, driverKinds: drivers, sending: sending
            )
        }

        XCTAssertEqual(details("retained", .readOnly), [
            .init(label: "Host", value: "Build Server"),
            .init(label: "Chat", value: "Scout"),
            .init(label: "Thread", value: "Retained"),
            .init(label: "Thread ID", value: "retained"),
            .init(label: "Send To", value: "Read-Only"),
            .init(label: "Configured Model", value: "gpt-5.5"),
            .init(label: "Configured Engine", value: "Codex")
        ])
        for id in ["main", "inherited"] {
            XCTAssertEqual(Array(details(id, .available).suffix(3)), [
                .init(label: "Send To", value: "This Thread"),
                .init(label: "Configured Model", value: "sonnet"),
                .init(label: "Configured Engine", value: "Claude")
            ])
        }
        XCTAssertFalse(details("missing", .unavailable).contains { $0.label.hasPrefix("Configured") })

        let native = ThreadChatFacts.destinationDetails(
            hostName: "This Mac", chatName: bot.name, threadID: "main", threadTitle: nil,
            bot: bot, driverKinds: [:], usesNativeMacEngine: true, sending: .available
        )
        XCTAssertEqual(native.last, .init(label: "Configured Engine", value: "Claude Code"))
    }

    func testComposerRouteMustMatchExactlyOneDisplayedOwnerAndThread() {
        let bot = MacComposerDraftAddress(host: .nativeThisMac, destination: .bot("Café"), threadId: "main")
        let room = MacComposerDraftAddress(host: .nativeThisMac, destination: .room("Café"), threadId: "main")
        func matches(_ address: MacComposerDraftAddress?, _ botID: String?, _ roomID: String?, _ thread: String = "main") -> Bool {
            ThreadChatFacts.matchesConversation(address, threadID: thread, botID: botID, roomID: roomID)
        }
        XCTAssertTrue(matches(bot, "Café", nil))
        XCTAssertTrue(matches(room, nil, "Café"))
        XCTAssertFalse(matches(nil, "Café", nil))
        XCTAssertFalse(matches(bot, "Café", "Café"))
        XCTAssertFalse(matches(bot, "Cafe\u{301}", nil))
        XCTAssertFalse(matches(bot, nil, "Café"))
        XCTAssertFalse(matches(room, nil, "Café", "older"))
        XCTAssertFalse(matches(room, nil, "Another Room"))
    }

    func testDestinationNeedsAnActiveRouteAndRespectsArchivedRoomTasks() {
        var roomTask = task()
        func sending(composer: Bool = true, route: Bool = true, live: Bool = true, off: Bool = false) -> ThreadChatFacts.SendAvailability {
            ThreadChatFacts.sendAvailability(
                task: roomTask, showsComposer: composer, hasRoute: route, connected: live, isOff: off
            )
        }
        XCTAssertEqual(sending(), .available)
        XCTAssertEqual(sending(route: false), .unavailable)
        XCTAssertEqual(sending(live: false), .unavailable)
        XCTAssertEqual(sending(off: true), .unavailable)
        XCTAssertEqual(sending(composer: false), .readOnly)
        roomTask.archivedAt = 123
        XCTAssertEqual(sending(), .readOnly)
        XCTAssertEqual(sending(route: false), .readOnly)
        let rows = ThreadChatFacts.destinationDetails(
            hostName: "This Mac", chatName: "Planning Room", threadID: roomTask.threadId,
            threadTitle: roomTask.title, bot: nil, driverKinds: [:], sending: sending()
        )
        XCTAssertTrue(rows.contains(.init(label: "Thread", value: "Thread")))
        XCTAssertTrue(rows.contains(.init(label: "Send To", value: "Read-Only")))
    }

    func testRoomDestinationOmitsUnknownFieldsAndEndpointCredentials() {
        let details = ThreadChatFacts.destinationDetails(
            hostName: "https://user:example@fleet.invalid/route?token=example",
            chatName: "Planning Room", threadID: "room-thread", threadTitle: "  ",
            bot: nil, driverKinds: [:], sending: .unavailable
        )
        let strip = ThreadChatFacts.make(
            status: nil, model: nil, engine: nil, task: nil, startedText: nil,
            destinationDetails: details
        )
        XCTAssertTrue(strip.hasContent)
        XCTAssertEqual(strip.details, [
            .init(label: "Chat", value: "Planning Room"),
            .init(label: "Thread ID", value: "room-thread"),
            .init(label: "Send To", value: "Unavailable")
        ])
        XCTAssertFalse(strip.accessibilityLabel.contains("example"))
    }

    func testRoomDetailsDescribeConfiguredAudienceWithoutGuessing() throws {
        func bot(_ id: String, _ name: String) throws -> Bot {
            try JSONDecoder().decode(Bot.self, from: Data("""
            {"id":"\(id)","threadId":"bot-\(id)","name":"\(name)","title":"","description":"",
             "notifications":true,"color":"blue","unread":false,"createdAt":1,
             "modelSelection":{"instanceId":"engine","model":"model"}}
            """.utf8))
        }
        func room(members: [String], kind: String, botID: String? = nil, thread: String = "room-thread") -> Room {
            var value = Room(id: "room", threadId: "room-thread", name: "Planning", memberIds: members,
                             defaultResponder: .init(kind: kind, botId: botID), bulletin: "", unread: false, createdAt: 1)
            if thread != "room-thread" {
                var nested = task()
                nested.threadId = thread
                value.tasks = [nested]
            }
            return value
        }
        let alpha = try bot("a", "Alpha")
        let beta = try bot("b", "Beta")

        XCTAssertEqual(ThreadChatFacts.roomDetails(room: room(members: ["a", "b"], kind: "everyone"), bots: [alpha, beta], threadID: "room-thread"), [
            .init(label: "Current Room Members", value: "Alpha, Beta"),
            .init(label: "Current Default Reply Policy", value: "Everyone (available members)")
        ])
        let destinationRows = ThreadChatFacts.destinationDetails(
            hostName: "This Mac", chatName: "Planning", threadID: "room-thread", threadTitle: nil,
            bot: nil, room: room(members: ["a", "b"], kind: "everyone"), roomBots: [alpha, beta],
            driverKinds: [:], sending: .readOnly
        )
        XCTAssertEqual(Array(destinationRows.suffix(2)), [
            .init(label: "Current Room Members", value: "Alpha, Beta"),
            .init(label: "Current Default Reply Policy", value: "Everyone (available members)")
        ])
        let noThreadRows = ThreadChatFacts.destinationDetails(
            hostName: "This Mac", chatName: "Planning", threadID: nil, threadTitle: nil,
            bot: nil, room: room(members: ["a", "b"], kind: "everyone"), roomBots: [alpha, beta],
            driverKinds: [:], sending: .unavailable
        )
        XCTAssertFalse(noThreadRows.contains { $0.label.hasPrefix("Current ") })
        XCTAssertEqual(ThreadChatFacts.roomDetails(room: room(members: ["a", "b"], kind: "mentions"), bots: [alpha, beta], threadID: "room-thread").last,
                       .init(label: "Current Default Reply Policy", value: "Mentioned available members"))
        XCTAssertEqual(ThreadChatFacts.roomDetails(room: room(members: ["a", "b"], kind: "agent", botID: "b"), bots: [alpha, beta], threadID: "room-thread").last,
                       .init(label: "Current Default Reply Policy", value: "Beta (when available)"))
        XCTAssertEqual(ThreadChatFacts.roomDetails(room: room(members: ["a"], kind: "future-policy"), bots: [alpha], threadID: "room-thread").last,
                       .init(label: "Current Default Reply Policy", value: "Unrecognized reply configuration"))

        let missing = ThreadChatFacts.roomDetails(room: room(members: ["missing"], kind: "member", botID: "missing"), bots: [], threadID: "room-thread")
        XCTAssertEqual(missing, [
            .init(label: "Current Room Members", value: "Unavailable member"),
            .init(label: "Current Default Reply Policy", value: "Unavailable configured member")
        ])
        let ambiguous = ThreadChatFacts.roomDetails(room: room(members: ["a"], kind: "member", botID: "a"), bots: [alpha, alpha], threadID: "room-thread")
        XCTAssertEqual(ambiguous, [
            .init(label: "Current Room Members", value: "Unavailable member"),
            .init(label: "Current Default Reply Policy", value: "Unavailable configured member")
        ])
        XCTAssertEqual(ThreadChatFacts.roomDetails(room: room(members: ["a", "a"], kind: "everyone"), bots: [alpha], threadID: "room-thread").first,
                       .init(label: "Current Room Members", value: "Unavailable (duplicate membership)"))
        XCTAssertTrue(ThreadChatFacts.roomDetails(room: room(members: ["a"], kind: "everyone"), bots: [alpha], threadID: "Room-thread").isEmpty)
        XCTAssertEqual(ThreadChatFacts.roomDetails(room: room(members: ["a"], kind: "everyone", thread: "nested-thread"), bots: [alpha], threadID: "nested-thread").count, 2)
        let unrelated = Room(id: "another-room", threadId: "another-thread", name: "Other", memberIds: ["a"],
                             defaultResponder: .init(kind: "everyone"), bulletin: "", unread: false, createdAt: 1)
        XCTAssertTrue(ThreadChatFacts.roomDetails(room: unrelated, bots: [alpha], threadID: "room-thread").isEmpty)
        var active = room(members: ["a"], kind: "member", botID: "a")
        var mainTask = task()
        mainTask.threadId = active.threadId
        active.tasks = [mainTask]
        XCTAssertEqual(ThreadChatFacts.roomDetails(room: active, bots: [alpha], threadID: active.threadId).last?.value,
                       "Alpha (when available)")
        var duplicateThread = room(members: ["a"], kind: "everyone", thread: "nested-thread")
        var repeatedTask = task()
        repeatedTask.threadId = "nested-thread"
        duplicateThread.tasks?.append(repeatedTask)
        XCTAssertTrue(ThreadChatFacts.roomDetails(room: duplicateThread, bots: [alpha], threadID: "nested-thread").isEmpty)
        let composed = try bot("Café", "Accent")
        XCTAssertEqual(ThreadChatFacts.roomDetails(
            room: room(members: ["Cafe\u{301}"], kind: "everyone"), bots: [composed], threadID: "room-thread"
        ).first?.value, "Unavailable member")
        let many = try (0..<8).map { try bot("id\($0)", "Name\($0)") }
        let bounded = ThreadChatFacts.roomDetails(
            room: room(members: (0..<8).map { "id\($0)" }, kind: "everyone"), bots: many, threadID: "room-thread"
        )
        XCTAssertEqual(bounded.first?.value, "Name0, Name1, Name2, Name3, Name4, Name5, +2 more")
        let sameName = try bot("c", "Alpha")
        let nameAmbiguity = ThreadChatFacts.roomDetails(
            room: room(members: ["a", "c"], kind: "member", botID: "a"), bots: [alpha, sameName], threadID: "room-thread"
        )
        XCTAssertEqual(nameAmbiguity.first?.value, "Ambiguous member name, Ambiguous member name")
        XCTAssertEqual(nameAmbiguity.last?.value, "Ambiguous configured member")
    }

    func testMessageCaptionShowsTimeAndToolWithoutTheLog() {
        XCTAssertEqual(
            ThreadChatFacts.messageCaption(role: .user, speakerName: "ignored", time: "3:42 PM", toolName: nil, toolDuration: nil),
            "You · 3:42 PM"
        )
        XCTAssertEqual(
            ThreadChatFacts.messageCaption(role: .bot, speakerName: " Scout ", time: "3:42 PM", toolName: "read_file", toolDuration: "120ms"),
            "Scout · 3:42 PM · read_file · 120ms"
        )
        XCTAssertEqual(
            ThreadChatFacts.messageCaption(role: .bot, speakerName: "  ", time: nil, toolName: nil, toolDuration: nil),
            "Bot"
        )
        XCTAssertEqual(
            ThreadChatFacts.messageCaption(role: .system, speakerName: nil, time: nil, toolName: nil, toolDuration: nil),
            "System"
        )
    }

    func testTaskDecodesStatsWithoutDroppingAnOlderTask() throws {
        let older = try JSONDecoder().decode(BotTask.self, from: Data(#"{"threadId":"t","title":"T","createdAt":1}"#.utf8))
        XCTAssertNil(older.stats)
        XCTAssertNil(older.messageCount)
        XCTAssertNil(older.startedAt)

        let json = """
        {"threadId":"t","title":"T","createdAt":1,"messageCount":4,"startedAt":9,"stats":{"turns":2,"steps":1,"modelMs":10,"turnsText":"nope","bogus":true},"usage":{"input":3,"output":1,"turns":2}}
        """
        let decoded = try JSONDecoder().decode(BotTask.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.stats?.turns, 2)
        let mistyped = try JSONDecoder().decode(BotTask.self, from: Data(#"{"threadId":"t","title":"T","createdAt":1,"stats":{"turns":"nope"}}"#.utf8))
        XCTAssertEqual(mistyped.stats?.turns, 0)
        XCTAssertEqual(decoded.stats?.steps, 1)
        XCTAssertEqual(decoded.stats?.modelMs, 10)
        XCTAssertEqual(decoded.messageCount, 4)
        XCTAssertEqual(decoded.startedAt, 9)
        XCTAssertEqual(decoded.usage?.input, 3)
        XCTAssertEqual(ThreadChatFacts.task(in: [decoded], threadId: "t")?.threadId, "t")
    }

    func testTaskStatsOmitsAnOutOfRangeOrNonFiniteCount() throws {
        let huge = #"{"threadId":"t","title":"T","createdAt":1,"stats":{"turns":1e20,"steps":3,"modelMs":12.5,"ttftSamples":1e20,"ttftMsSum":4}}"#
        let decoded = try JSONDecoder().decode(BotTask.self, from: Data(huge.utf8))
        XCTAssertEqual(decoded.threadId, "t")
        XCTAssertEqual(decoded.stats?.turns, 0)
        XCTAssertEqual(decoded.stats?.steps, 3)
        XCTAssertEqual(decoded.stats?.modelMs, 12.5)
        XCTAssertNil(decoded.stats?.ttftSamples)
        XCTAssertEqual(decoded.stats?.ttftMsSum, 4)

        let negative = #"{"threadId":"t","title":"T","createdAt":1,"stats":{"turns":-1e20,"steps":2.5,"ttftSamples":1.2}}"#
        let below = try JSONDecoder().decode(BotTask.self, from: Data(negative.utf8))
        XCTAssertEqual(below.stats?.turns, 0)
        XCTAssertEqual(below.stats?.steps, 3)
        XCTAssertEqual(below.stats?.ttftSamples, 1)

        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        let nonFinite = #"{"threadId":"t","title":"T","createdAt":1,"stats":{"turns":"Infinity","steps":"NaN","ttftSamples":"-Infinity","modelMs":8}}"#
        let skipped = try decoder.decode(BotTask.self, from: Data(nonFinite.utf8))
        XCTAssertEqual(skipped.stats?.turns, 0)
        XCTAssertEqual(skipped.stats?.steps, 0)
        XCTAssertNil(skipped.stats?.ttftSamples)
        XCTAssertEqual(skipped.stats?.modelMs, 8)
    }
}
