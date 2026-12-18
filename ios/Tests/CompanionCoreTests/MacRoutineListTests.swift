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
}
