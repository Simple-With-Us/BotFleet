// The Mac window's routine editor (BF-2769).
//
// The rules live in the core so `swift test` can hold them to the harness's
// answers:  the name and the prompt are cut where the harness cuts them, the
// bot is required, the run location is one the harness knows, and one run
// stays inside the range the harness keeps it in.  The last case holds the
// editor's form to the bytes the client actually sends.
#if os(macOS)
import XCTest
@testable import CompanionCore

final class MacRoutineEditorTests: XCTestCase {
    private let zone = TimeZone(identifier: "America/Chicago")!

    // MARK: - The refusals

    func testTheFormRefusesEachMissingPiece() {
        var model = MacRoutineEditorModel.blank(timeZone: zone)
        XCTAssertEqual(model.problem, "Give the routine a name")

        model = validModel()
        XCTAssertNil(model.problem)

        model.name = "   "
        XCTAssertEqual(model.problem, "Give the routine a name")

        model = validModel()
        model.prompt = "\n"
        XCTAssertEqual(model.problem, "Tell the Bot what to do")

        model = validModel()
        model.botId = ""
        XCTAssertEqual(model.problem, "Choose a Bot")

        model = validModel()
        model.runOn = "phone"
        XCTAssertEqual(model.problem, "Choose where this routine runs")

        model = validModel()
        model.kind = .unknown
        XCTAssertEqual(model.problem, "Choose a supported schedule")

        model = validModel()
        model.weekdays = []
        XCTAssertEqual(model.problem, "Pick at least one day")

        model = validModel()
        model.timeZone = "Middle Earth"
        XCTAssertEqual(model.problem, "Choose a valid timezone")

        model = validModel()
        model.durationMinutes = 5
        XCTAssertEqual(model.problem, "Allow between 15 and 240 minutes")

        model = validModel()
        model.durationMinutes = 900
        XCTAssertEqual(model.problem, "Allow between 15 and 240 minutes")
    }

    func testTheNameAndThePromptAreCutWhereTheHarnessCutsThem() {
        var model = validModel()
        model.name = String(repeating: "a", count: 120)
        XCTAssertEqual(model.problem, "Name must be 80 characters or fewer")

        model = validModel()
        model.prompt = String(repeating: "b", count: 20_050)
        XCTAssertEqual(model.problem, "Prompt must be 20,000 characters or fewer")

        //  The harness cuts the two itself;  the editor sends the cut value,
        //  so a request never carries more than the harness keeps.
        model.name = "  Standup summary  "
        model.prompt = String(repeating: "b", count: 20_050)
        let input = model.input()
        XCTAssertEqual(input.name, "Standup summary")
        XCTAssertEqual(input.prompt.count, 20_000)
    }

    func testOneRunStaysInsideTheHarnessRange() {
        var model = validModel()
        model.durationMinutes = 5
        XCTAssertEqual(model.input().durationMinutes, 15)

        model.durationMinutes = 900
        XCTAssertEqual(model.input().durationMinutes, 240)

        model.durationMinutes = 45
        XCTAssertEqual(model.input().durationMinutes, 45)
    }

    // MARK: - The schedule helpers

    func testTheDailyScheduleCarriesTheTimeTheDaysAndTheZone() {
        var model = validModel()
        model.kind = .daily
        model.dailyTime = wallClock(hour: 9, minute: 5)
        model.weekdays = [3, 1, 2]

        let schedule = model.schedule()
        XCTAssertEqual(schedule.type, .daily)
        XCTAssertEqual(schedule.time, "09:05")
        XCTAssertEqual(schedule.weekdays, [1, 2, 3])
        XCTAssertEqual(schedule.timeZone, "America/Chicago")
    }

    func testANewRoutineStoresTheZoneTheFormShows() {
        //  The form names the zone it read the time in;  a new routine stores
        //  that zone, so the label and the saved schedule never disagree.
        let model = MacRoutineEditorModel.blank(timeZone: zone)
        XCTAssertEqual(model.timeZone, "America/Chicago")
        XCTAssertEqual(model.schedule().timeZone, "America/Chicago")
    }

    func testTheOneTimeScheduleCarriesTheInstantAndNothingElse() {
        var model = validModel()
        model.kind = .once
        model.onceAt = Date(timeIntervalSince1970: 1_700_000_000)

        let schedule = model.schedule()
        XCTAssertEqual(schedule.type, .once)
        XCTAssertEqual(schedule.at, 1_700_000_000_000)
        XCTAssertNil(schedule.time)
        XCTAssertNil(schedule.weekdays)
        XCTAssertNil(schedule.timeZone)
    }

    func testTheEditorReadsTheHarnessScheduleBack() {
        let routine = makeRoutine(
            schedule: .daily(time: "09:00", weekdays: [1, 3], timeZone: "Asia/Tokyo")
        )
        let model = MacRoutineEditorModel.editing(routine, currentTimeZone: zone)

        XCTAssertEqual(model.kind, .daily)
        XCTAssertEqual(model.weekdays, [1, 3])
        XCTAssertEqual(model.timeZone, "Asia/Tokyo")
        XCTAssertEqual(model.durationMinutes, 30)
        XCTAssertEqual(model.enabled, true)
        XCTAssertEqual(model.runOn, "bot")
        XCTAssertNil(model.problem)
        XCTAssertEqual(
            MacRoutineEditorModel.clockTime(model.dailyTime, in: TimeZone(identifier: "Asia/Tokyo")!),
            "09:00"
        )
    }

    func testALegacyHostZoneIsShownAndNotStoredAgain() {
        //  The harness sends its effective zone even for a host-local
        //  schedule.  The editor shows it, and leaves it out again when the
        //  schedule is saved, so the routine keeps its old shape.
        let routine = makeRoutine(
            schedule: .daily(time: "09:00", weekdays: [1, 2, 3, 4, 5], timeZone: "America/Chicago"),
            timeZoneSource: "host"
        )
        let model = MacRoutineEditorModel.editing(routine, currentTimeZone: zone)

        XCTAssertEqual(model.timeZone, "America/Chicago")
        XCTAssertNil(model.updateTimeZone)
        XCTAssertNil(model.schedule().timeZone)
    }

    func testAFutureScheduleKindIsRefusedRatherThanGuessed() {
        let routine = makeRoutine(schedule: RoutineSchedule(type: .unknown))
        let model = MacRoutineEditorModel.editing(routine, currentTimeZone: zone)

        XCTAssertEqual(model.kind, .unknown)
        XCTAssertEqual(model.problem, "Choose a supported schedule")
    }

    func testTheSummaryNamesTheDaysAndTheZone() {
        XCTAssertEqual(
            MacRoutineEditorModel.summary(
                for: .daily(time: "09:00", weekdays: [1, 2, 3, 4, 5], timeZone: "America/Chicago")
            ),
            "Weekdays at 09:00 · America/Chicago"
        )
        XCTAssertEqual(
            MacRoutineEditorModel.summary(for: .daily(time: "09:00", weekdays: [0, 6], timeZone: nil)),
            "Sun, Sat at 09:00 · paired computer zone"
        )
        XCTAssertEqual(
            MacRoutineEditorModel.summary(
                for: .daily(time: "09:00", weekdays: [0, 1, 2, 3, 4, 5, 6], timeZone: nil)
            ),
            "Every day at 09:00 · paired computer zone"
        )
        XCTAssertEqual(
            MacRoutineEditorModel.summary(for: RoutineSchedule(type: .unknown)),
            "Newer schedule"
        )
    }

    // MARK: - The request

    func testTheRequestBodyIsWhatTheClientSends() throws {
        var model = validModel()
        model.kind = .daily
        model.dailyTime = wallClock(hour: 9, minute: 5)
        model.weekdays = [1, 2, 3, 4, 5]

        let body = CompanionClient.routineBody(model.input())
        XCTAssertEqual(body["name"] as? String, "Standup summary")
        XCTAssertEqual(body["prompt"] as? String, "Summarize what changed since yesterday.")
        XCTAssertEqual(body["botId"] as? String, "bot-1")
        XCTAssertEqual(body["runOn"] as? String, "bot")
        XCTAssertEqual(body["durationMinutes"] as? Int, 30)
        XCTAssertNil(
            body["enabled"],
            "a routine that does not exist yet leaves the harness's own default alone"
        )

        let schedule = try XCTUnwrap(body["schedule"] as? [String: Any])
        XCTAssertEqual(schedule["type"] as? String, "daily")
        XCTAssertEqual(schedule["time"] as? String, "09:05")
        XCTAssertEqual(schedule["weekdays"] as? [Int], [1, 2, 3, 4, 5])
        XCTAssertEqual(schedule["timeZone"] as? String, "America/Chicago")
    }

    func testAnEditedRoutineCarriesItsOwnEnabledState() throws {
        var model = validModel()
        model.enabled = false

        let body = CompanionClient.routineBody(model.input())
        XCTAssertEqual(body["enabled"] as? Bool, false)
    }

    // MARK: - The fixtures

    private func validModel() -> MacRoutineEditorModel {
        var model = MacRoutineEditorModel.blank(timeZone: zone)
        model.name = "Standup summary"
        model.prompt = "Summarize what changed since yesterday."
        model.botId = "bot-1"
        model.timeZone = "America/Chicago"
        return model
    }

    /// A wall-clock time in the editor's own zone, so the test never has to
    /// know which offset that day carried.
    private func wallClock(hour: Int, minute: Int) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar.date(
            from: DateComponents(year: 2026, month: 3, day: 2, hour: hour, minute: minute, second: 0)
        )!
    }

    private func makeRoutine(
        schedule: RoutineSchedule,
        timeZoneSource: String? = nil
    ) -> Routine {
        Routine(
            id: "routine-1",
            name: "Standup summary",
            prompt: "Summarize what changed since yesterday.",
            botId: "bot-1",
            runOn: "bot",
            enabled: true,
            schedule: schedule,
            scheduleTimeZoneSource: timeZoneSource,
            durationMinutes: 30,
            nextRunAt: nil,
            createdAt: 1,
            updatedAt: 1
        )
    }
}
#endif
