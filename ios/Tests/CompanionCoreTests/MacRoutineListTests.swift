import Foundation
import XCTest
@testable import CompanionCore

final class MacRoutineListTests: XCTestCase {
    func testAnEmptyDatabaseHasNoSavedDefinitions() async throws {
        let database = try DatabaseService(path: ":memory:")
        let definitions = try await MacSavedRoutineDefinition.read(from: database)
        XCTAssertTrue(definitions.isEmpty)
    }

    func testImportedAndPartialDefinitionsRemainVisibleWithoutSchedulingAnything() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let bots = #"[{"id":"fixture-bot","threadId":"fixture-thread","name":"Builder","createdAt":1700000000000}]"#
        try Data(bots.utf8).write(to: root.appendingPathComponent("bots.json"))
        let routines = """
        {
          "routines": [
            {
              "id": "full", "name": "Daily Review", "botId": "fixture-bot", "enabled": true,
              "prompt": "Review the fixture.", "runOn": "bot", "durationMinutes": 30,
              "schedule": {"type":"daily","time":"09:00","weekdays":[1],"timeZone":"America/Chicago"},
              "nextRunAt": 1700050000000, "createdAt": 1700000010000, "updatedAt": 1700000020000
            },
            {
              "id": "partial", "name": "Legacy Review", "botId": "fixture-bot", "enabled": false,
              "prompt": "Review the older fixture.",
              "schedule": {"type":"once","at":1700000100000}, "createdAt": 1700000030000
            },
            {
              "id": "unknown", "name": "Imported Cron", "botId": "fixture-bot", "enabled": false,
              "schedule": "0 9 * * *", "createdAt": 1700000040000
            }
          ]
        }
        """
        try Data(routines.utf8).write(to: root.appendingPathComponent("routines.json"))
        let database = try DatabaseService(path: ":memory:")
        _ = try await StoreImporter().importStore(from: root, into: database)
        let before = try await database.loadRoutines()
        let definitions = try await MacSavedRoutineDefinition.read(from: database)

        XCTAssertEqual(definitions.map(\.id), ["full", "partial", "unknown"])
        XCTAssertEqual(definitions.map(\.name), ["Daily Review", "Legacy Review", "Imported Cron"])
        XCTAssertEqual(definitions.map(\.savedEnabled), [true, false, false])
        XCTAssertEqual(definitions[0].botId, "fixture-bot")
        XCTAssertEqual(definitions[0].schedule, .daily(time: "09:00", weekdays: [1], timeZone: "America/Chicago"))
        XCTAssertEqual(definitions[0].prompt, "Review the fixture.")
        XCTAssertEqual(definitions[1].schedule?.type, .once)
        XCTAssertEqual(definitions[1].prompt, "Review the older fixture.")
        XCTAssertNil(definitions[2].schedule)
        let after = try await database.loadRoutines()
        XCTAssertEqual(after, before)
        let runs = try await database.loadRoutineRuns(forRoutine: "full")
        XCTAssertTrue(runs.isEmpty)
    }

    func testHostSwitchAndSameHostReconnectDiscardPreviousLoadsAndErrors() {
        let native = MacRoutineList.Target(route: .thisMac, generation: UUID(), source: .native)
        let hosted = MacRoutineList.Target(route: .server(id: "fixture", name: "Fixture"), generation: UUID(), source: .harness)
        var list = MacRoutineList()
        let first = list.begin(for: native)
        let server = list.begin(for: hosted)
        list.finish(first, current: hosted, result: .failed("Late native reply"))
        XCTAssertEqual(list.target, hosted)
        XCTAssertTrue(list.isLoading)
        XCTAssertNil(list.failure)

        list.finish(server, current: hosted, result: .loaded(.scheduled([])))
        XCTAssertEqual(list.rows, .scheduled([]))
        XCTAssertFalse(list.isLoading)

        let disconnected = list.begin(for: hosted)
        let reconnected = MacRoutineList.Target(route: hosted.route, generation: UUID(), source: .harness)
        list.finish(disconnected, current: reconnected, result: .loaded(.scheduled([])))
        XCTAssertNil(list.target)
        XCTAssertNil(list.rows)
        XCTAssertFalse(list.isLoading)
    }

    func testOnlyNewestLoadPublishesAndAWriteInvalidatesAnOlderRead() throws {
        let target = MacRoutineList.Target(route: .server(id: "fixture", name: "Fixture"), generation: UUID(), source: .harness)
        var list = MacRoutineList()
        let slow = list.begin(for: target)
        let latest = list.begin(for: target)
        list.finish(slow, current: target, result: .failed("Superseded"))
        XCTAssertTrue(list.isLoading)
        XCTAssertNil(list.failure)
        list.finish(latest, current: target, result: .loaded(.scheduled([])))
        XCTAssertEqual(list.rows, .scheduled([]))

        let pending = list.begin(for: target)
        let routine = try JSONDecoder().decode(Routine.self, from: Data("""
        {"id":"new","name":"Fixture","prompt":"Check","botId":"b","runOn":"bot",
         "enabled":false,"durationMinutes":30,"schedule":{"type":"once","at":1},"createdAt":1,"updatedAt":1}
        """.utf8))
        list.updateScheduled(for: target) { $0.append(routine) }
        list.finish(pending, current: target, result: .loaded(.scheduled([])))
        XCTAssertEqual(list.rows, .scheduled([routine]))
        XCTAssertFalse(list.isLoading)
    }

    func testNativeTargetNeverAcceptsScheduledRowsOrHostedWrites() {
        let native = MacRoutineList.Target(route: .thisMac, generation: UUID(), source: .native)
        var list = MacRoutineList()
        let request = list.begin(for: native)
        list.finish(request, current: native, result: .loaded(.scheduled([])))
        XCTAssertNil(list.rows)

        let reload = list.begin(for: native)
        list.finish(reload, current: native, result: .loaded(.saved([])))
        list.updateScheduled(for: native) { _ in XCTFail("Native listing cannot apply a hosted write") }
        XCTAssertEqual(list.rows, .saved([]))
    }

    func testRunHistoryAcceptsOnlyTheNewestHostedReadAndKeepsDefinitions() throws {
        let target = hostedTarget()
        let older = try sampleRun(id: "run_old", scheduledFor: 9)
        let newest = try sampleRun()
        let tied = try sampleRun(id: "run_2")
        let routine = try JSONDecoder().decode(Routine.self, from: Data("""
        {"id":"r1","name":"Fixture","prompt":"Check","botId":"b1","runOn":"bot",
         "enabled":false,"durationMinutes":30,"schedule":{"type":"once","at":10},"createdAt":1,"updatedAt":1}
        """.utf8))
        var list = MacRoutineList()
        let slow = list.begin(for: target)
        let latest = list.begin(for: target)
        list.finish(slow, current: target, result: .loaded(.scheduled([])), runs: [older])
        XCTAssertTrue(list.runs.isEmpty)
        list.finish(latest, current: target, result: .loaded(.scheduled([routine])), runs: [tied, older, newest])
        XCTAssertEqual(list.runs, [newest, tied, older])
        XCTAssertEqual(list.rows, .scheduled([routine]))

        let pending = list.begin(for: target)
        list.updateScheduled(for: target) { $0[0].enabled = true }
        list.finish(pending, current: target, result: .loaded(.scheduled([])), runs: [older])
        XCTAssertEqual(list.runs, [newest, tied, older])
        var updated = routine
        updated.enabled = true
        XCTAssertEqual(list.rows, .scheduled([updated]))
    }

    func testRunHistoryClearsAcrossConnectionsAndNeverLoadsForNative() throws {
        let target = hostedTarget()
        let first = try sampleRun()
        var list = loaded(on: target, runs: [first])
        let pending = list.begin(for: target)
        let reconnect = hostedTarget()
        list.finish(pending, current: reconnect, result: .loaded(.scheduled([])), runs: [first])
        XCTAssertTrue(list.runs.isEmpty)

        list = loaded(on: target, runs: [first])
        let native = MacRoutineList.Target(route: .thisMac, generation: UUID(), source: .native)
        let nativeRequest = list.begin(for: native)
        XCTAssertTrue(list.runs.isEmpty)
        list.finish(nativeRequest, current: native, result: .loaded(.saved([])), runs: [first])
        XCTAssertTrue(list.runs.isEmpty)
        XCTAssertEqual(list.rows, .saved([]))
        XCTAssertFalse(list.canAcknowledge(first, on: native))
    }

    func testAcknowledgementRequiresAnExactUniqueUnseenFailureOrMiss() throws {
        let target = hostedTarget()
        let failed = try sampleRun()
        let missed = try sampleRun(id: "run_missed", status: "missed")
        let waiting = try sampleRun(id: "run_waiting", status: "waiting")
        let invalid = try sampleRun(id: "run/bad")
        let canonicallyEquivalent = try sampleRun(id: "run_K")
        let duplicate = try sampleRun(id: "run_duplicate")
        var seen = try sampleRun(id: "run_seen")
        seen.seenAt = 12
        let original = loaded(on: target, runs: [failed, missed, waiting, invalid, duplicate, duplicate, seen, canonicallyEquivalent])

        XCTAssertTrue(original.canAcknowledge(failed, on: target))
        XCTAssertTrue(original.canAcknowledge(missed, on: target))
        for unavailable in [waiting, invalid, duplicate, seen] {
            XCTAssertFalse(original.canAcknowledge(unavailable, on: target))
        }
        var otherBytes = canonicallyEquivalent
        otherBytes.id = "run_K"
        XCTAssertFalse(original.canAcknowledge(otherBytes, on: target))
        XCTAssertFalse(original.canAcknowledge(failed, on: hostedTarget()))

        var list = original
        let pending = list.begin(for: target)
        XCTAssertFalse(list.canAcknowledge(failed, on: target))
        list.finish(pending, current: target, result: .failed("Host unavailable"), runs: [failed])
        XCTAssertFalse(list.canAcknowledge(failed, on: target))
    }

    func testAcknowledgementReceiptsOnlyChangeSeenAtOnTheExactStillCurrentRow() throws {
        let target = hostedTarget()
        var original = try sampleRun()
        original.botId = "Café"
        var receipt = original
        receipt.seenAt = 12
        var list = loaded(on: target, runs: [original])

        var changed = receipt
        changed.botId = "Cafe\u{301}"
        XCTAssertFalse(list.recordAcknowledgement(changed, for: original, on: target))
        changed = receipt
        changed.status = "completed"
        XCTAssertFalse(list.recordAcknowledgement(changed, for: original, on: target))
        changed = receipt
        changed.id = "run_other"
        XCTAssertFalse(list.recordAcknowledgement(changed, for: original, on: target))
        for time in [nil, 0, -1, .infinity, .nan] as [Double?] {
            changed = receipt
            changed.seenAt = time
            XCTAssertFalse(list.recordAcknowledgement(changed, for: original, on: target))
        }
        XCTAssertEqual(list.runs, [original])
        XCTAssertTrue(list.recordAcknowledgement(receipt, for: original, on: target))
        XCTAssertEqual(list.runs, [receipt])
        XCTAssertFalse(list.recordAcknowledgement(receipt, for: original, on: target))
    }

    func testReceiptConfirmsIdentityButDoesNotOverwriteTheDisplayedReport() throws {
        let target = hostedTarget()
        var original = try sampleRun()
        original.error = "Café"
        var list = loaded(on: target, runs: [original])
        var receipt = original
        receipt.error = "Cafe\u{301}"
        receipt.output = "New report"
        receipt.seenAt = 12
        XCTAssertTrue(list.recordAcknowledgement(receipt, for: original, on: target))
        let updated = try XCTUnwrap(list.runs.first)
        XCTAssertEqual(updated.seenAt, 12)
        XCTAssertNil(updated.output)
        XCTAssertEqual(Array(try XCTUnwrap(updated.error).utf8), Array("Café".utf8))
    }

    func testDefinitionsOnlyRefreshPreservesHistoryUntilAnExplicitEmptySnapshot() throws {
        let target = hostedTarget()
        let run = try sampleRun()
        var list = loaded(on: target, runs: [run])
        let first = list.begin(for: target)
        list.finish(first, current: target, result: .loaded(.scheduled([])))
        XCTAssertEqual(list.runs, [run])
        XCTAssertTrue(list.canAcknowledge(run, on: target))
        let second = list.begin(for: target)
        list.finish(second, current: target, result: .loaded(.scheduled([])), runs: [])
        XCTAssertTrue(list.runs.isEmpty)
        XCTAssertFalse(list.canAcknowledge(run, on: target))
    }

    func testCancelRejectsCombinedStaleAndUnidentifiedRuns() throws {
        let target = hostedTarget()
        var parent = try sampleRun(status: "running")
        var child = try sampleRun(id: "run_2", status: "running")
        XCTAssertFalse(loaded(on: target, runs: [parent]).canCancel(parent, on: target))
        parent.startedAt = 11
        child.startedAt = 11
        child.coalescedInto = parent.id
        var list = loaded(on: target, runs: [child, parent])
        XCTAssertFalse(list.canCancel(parent, on: target))
        XCTAssertFalse(list.canCancel(child, on: target))
        list = loaded(on: target, runs: [parent])
        XCTAssertTrue(list.canCancel(parent, on: target))
        XCTAssertFalse(list.canCancel(parent, on: hostedTarget()))
        var changed = parent
        changed.startedAt = 12
        XCTAssertFalse(list.canCancel(changed, on: target))
        let refresh = list.begin(for: target)
        XCTAssertFalse(list.canCancel(parent, on: target))
        list.finish(refresh, current: target, result: .loaded(.scheduled([])), runs: [changed])
        XCTAssertFalse(list.canCancel(parent, on: target))
        XCTAssertTrue(list.canCancel(changed, on: target))
    }

    func testWaitingRunLinksRequireAUniqueCurrentRowAndTheSameConnection() throws {
        let target = hostedTarget()
        let run = try sampleRun(status: "waiting")
        var list = loaded(on: target, runs: [run])
        XCTAssertTrue(list.isCurrent(run, on: target))
        XCTAssertFalse(list.canAcknowledge(run, on: target))
        XCTAssertFalse(list.isCurrent(run, on: hostedTarget()))
        var changed = run
        changed.threadId = "t2"
        XCTAssertFalse(list.isCurrent(changed, on: target))
        let request = list.begin(for: target)
        XCTAssertFalse(list.isCurrent(run, on: target))
        list.finish(request, current: target, result: .loaded(.scheduled([])), runs: [run, changed])
        XCTAssertFalse(list.isCurrent(run, on: target))
    }

    func testLateAcknowledgementCannotReplaceRefreshedRunHistory() throws {
        let target = hostedTarget()
        let original = try sampleRun()
        var receipt = original
        receipt.seenAt = 12
        var list = loaded(on: target, runs: [original])
        let reload = list.begin(for: target)
        XCTAssertFalse(list.recordAcknowledgement(receipt, for: original, on: target))

        var refreshed = original
        refreshed.output = "Refreshed output"
        refreshed.seenAt = 13
        list.finish(reload, current: target, result: .loaded(.scheduled([])), runs: [refreshed])
        XCTAssertFalse(list.recordAcknowledgement(receipt, for: original, on: target))
        XCTAssertEqual(list.runs, [refreshed])
    }

    private func hostedTarget() -> MacRoutineList.Target {
        .init(route: .server(id: "fixture", name: "Fixture"), generation: UUID(), source: .harness)
    }

    private func loaded(on target: MacRoutineList.Target, runs: [RoutineRun]) -> MacRoutineList {
        var list = MacRoutineList()
        let request = list.begin(for: target)
        list.finish(request, current: target, result: .loaded(.scheduled([])), runs: runs)
        return list
    }

    private func sampleRun(id: String = "run_1", status: String = "failed", scheduledFor: Double = 10) throws -> RoutineRun {
        let json = """
        {"id":"\(id)","routineId":"r1","routineName":"Fixture","botId":"b1","runOn":"bot",
         "scheduledFor":\(scheduledFor),"status":"\(status)","manual":false,"createdAt":9,"threadId":"t1"}
        """
        return try JSONDecoder().decode(RoutineRun.self, from: Data(json.utf8))
    }
}
