#if os(macOS)
import Foundation

/// The Mac window's routine editor (BF-2769).
///
/// The rules here are the harness's own:  `sanitizeInput` in
/// `server/routines.ts` trims and cuts the name and the prompt, asks for a
/// bot, accepts only the run locations it knows, and keeps one run between
/// 15 and 240 minutes.  The editor applies the same rules before it sends
/// anything, so a form the harness would refuse is caught in the window, in
/// the harness's own words.
///
/// The rules live in the core rather than in a view, so `swift test` can hold
/// them to the harness's answers.
public struct MacRoutineEditorModel {
    /// The name the harness shows in the routine list.
    public var name: String
    /// What the bot should do when the routine runs.
    public var prompt: String
    /// The bot that runs it.
    public var botId: String
    /// Where it runs:  `bot` on this computer's setup, `cloud` on the bot's
    /// cloud desktop.  The harness still accepts the older `maus` for the
    /// local destination.
    public var runOn: String
    /// Whether the routine is live.  `nil` for a routine that does not exist
    /// yet, so the harness's own default (enabled) applies.
    public var enabled: Bool?
    /// When it runs.
    public var kind: RoutineSchedule.Kind
    /// The instant of a one-time routine.
    public var onceAt: Date
    /// The wall-clock time of a daily routine, read in the editor's zone.
    public var dailyTime: Date
    /// The days a daily routine repeats on (0 is Sunday).
    public var weekdays: Set<Int>
    /// The zone a daily routine repeats in.
    public var timeZone: String?
    /// How long one run may take, in minutes.
    public var durationMinutes: Int
    /// The kind the saved routine had, so a legacy host-local schedule keeps
    /// its old shape instead of gaining a stored zone.
    public var existingScheduleType: RoutineSchedule.Kind?
    /// Where the saved routine's zone came from:  `host` means the harness
    /// supplied it for display only and it is not stored again.
    public var scheduleTimeZoneSource: String?

    public init(
        name: String = "",
        prompt: String = "",
        botId: String = "",
        runOn: String = MacRoutineEditorModel.botRunOn,
        enabled: Bool? = nil,
        kind: RoutineSchedule.Kind = .daily,
        onceAt: Date = Date(),
        dailyTime: Date = Date(),
        weekdays: Set<Int> = [1, 2, 3, 4, 5],
        timeZone: String? = nil,
        durationMinutes: Int = 30,
        existingScheduleType: RoutineSchedule.Kind? = nil,
        scheduleTimeZoneSource: String? = nil
    ) {
        self.name = name
        self.prompt = prompt
        self.botId = botId
        self.runOn = runOn
        self.enabled = enabled
        self.kind = kind
        self.onceAt = onceAt
        self.dailyTime = dailyTime
        self.weekdays = weekdays
        self.timeZone = timeZone
        self.durationMinutes = durationMinutes
        self.existingScheduleType = existingScheduleType
        self.scheduleTimeZoneSource = scheduleTimeZoneSource
    }

    // MARK: - The harness's limits

    /// The longest name the harness keeps.
    public static let maximumNameLength = 80
    /// The longest prompt the harness keeps.
    public static let maximumPromptLength = 20_000
    /// The prompt limit as a person reads it, grouped the way the rest of the
    /// window writes numbers.  Swift interpolates an `Int` without a
    /// separator, so the text is built once, in a fixed locale, rather than
    /// by the runtime's.
    public static let maximumPromptLengthText: String = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: MacRoutineEditorModel.maximumPromptLength))
            ?? "\(MacRoutineEditorModel.maximumPromptLength)"
    }()
    /// The shortest run the harness keeps.
    public static let minimumDurationMinutes = 15
    /// The longest run the harness keeps.
    public static let maximumDurationMinutes = 240
    /// Where a routine may run.  The harness accepts these three and refuses
    /// anything else.
    public static let allowedRunOnValues = ["bot", "cloud", "maus"]
    /// The local destination, in the harness's own word.
    public static let botRunOn = "bot"
    /// The cloud desktop destination, in the harness's own word.
    public static let cloudRunOn = "cloud"
    /// The days of the week, in the order the picker shows them.
    public static let dayNames = [
        "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
    ]
    /// The one-letter days of the picker.
    public static let dayLetters = ["S", "M", "T", "W", "T", "F", "S"]

    // MARK: - The form

    /// A routine that does not exist yet:  daily at 09:00 on weekdays, on
    /// this computer.
    public static func blank(
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> MacRoutineEditorModel {
        MacRoutineEditorModel(
            kind: .daily,
            onceAt: now.addingTimeInterval(3_600),
            dailyTime: routineEditorTimeDate(nil, in: timeZone),
            weekdays: [1, 2, 3, 4, 5],
            //  A new routine stores the zone the form shows, the way the
            //  phone sends it, so the label and the stored schedule agree.
            timeZone: timeZone.identifier
        )
    }

    /// The form for a routine that already exists.
    public static func editing(
        _ routine: Routine,
        currentTimeZone: TimeZone = .current
    ) -> MacRoutineEditorModel {
        // The harness sends its effective zone even for a legacy host-local
        // schedule.  Keep it for a truthful display, and leave it out again
        // when that schedule is saved.
        let effective = routineEditorTimeZoneIdentifier(
            effectiveTimeZone: routine.schedule.timeZone,
            existingScheduleType: routine.schedule.type,
            currentTimeZone: currentTimeZone
        )
        let editorZone = effective.flatMap(TimeZone.init(identifier:)) ?? currentTimeZone
        return MacRoutineEditorModel(
            name: routine.name,
            prompt: routine.prompt,
            botId: routine.botId,
            runOn: routine.runOn,
            enabled: routine.enabled,
            kind: routine.schedule.type,
            onceAt: routine.schedule.at.map { Date(timeIntervalSince1970: $0 / 1_000) }
                ?? Date().addingTimeInterval(3_600),
            dailyTime: routineEditorTimeDate(routine.schedule.time, in: editorZone),
            weekdays: Set(routine.schedule.weekdays ?? [1, 2, 3, 4, 5]),
            timeZone: effective,
            durationMinutes: routine.durationMinutes,
            existingScheduleType: routine.schedule.type,
            scheduleTimeZoneSource: routine.scheduleTimeZoneSource
        )
    }

    /// The zone the daily time is read in.
    public var editorTimeZone: TimeZone {
        timeZone.flatMap(TimeZone.init(identifier:)) ?? .current
    }

    /// The days the harness accepts (0 is Sunday), in order.
    public var validWeekdays: [Int] {
        weekdays.filter { (0...6).contains($0) }.sorted()
    }

    // MARK: - The rules

    /// What the form still needs, in the harness's own words.  `nil` means
    /// the harness will accept this form.
    public var problem: String? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty { return "Give the routine a name" }
        if trimmedName.count > MacRoutineEditorModel.maximumNameLength {
            return "Name must be \(MacRoutineEditorModel.maximumNameLength) characters or fewer"
        }
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPrompt.isEmpty { return "Tell the Bot what to do" }
        if trimmedPrompt.count > MacRoutineEditorModel.maximumPromptLength {
            return "Prompt must be \(MacRoutineEditorModel.maximumPromptLengthText) characters or fewer"
        }
        if botId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "Choose a Bot" }
        if !MacRoutineEditorModel.allowedRunOnValues.contains(runOn) { return "Choose where this routine runs" }
        switch kind {
        case .unknown:
            return "Choose a supported schedule"
        case .once:
            break
        case .daily:
            if validWeekdays.isEmpty { return "Pick at least one day" }
            if let timeZone, TimeZone(identifier: timeZone) == nil { return "Choose a valid timezone" }
        }
        if durationMinutes < MacRoutineEditorModel.minimumDurationMinutes
            || durationMinutes > MacRoutineEditorModel.maximumDurationMinutes {
            return "Allow between \(MacRoutineEditorModel.minimumDurationMinutes) and \(MacRoutineEditorModel.maximumDurationMinutes) minutes"
        }
        return nil
    }

    /// The schedule this form describes.
    public func schedule() -> RoutineSchedule {
        switch kind {
        case .once:
            return .once(at: onceAt)
        case .daily:
            return .daily(
                time: MacRoutineEditorModel.clockTime(dailyTime, in: editorTimeZone),
                weekdays: validWeekdays,
                timeZone: updateTimeZone
            )
        case .unknown:
            return RoutineSchedule(type: .unknown)
        }
    }

    /// The zone the saved routine carries.  A legacy host-local schedule
    /// keeps its old shape:  the zone is shown, but it is not stored again.
    public var updateTimeZone: String? {
        routineTimeZoneForUpdate(
            effectiveTimeZone: timeZone,
            source: scheduleTimeZoneSource,
            existingScheduleType: existingScheduleType
        )
    }

    /// The request the editor sends.  The name and the prompt are trimmed
    /// and cut to the harness's limits, and one run is kept inside the range
    /// the harness keeps it in.
    public func input() -> RoutineInput {
        RoutineInput(
            name: String(
                name.trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(MacRoutineEditorModel.maximumNameLength)
            ),
            prompt: String(
                prompt.trimmingCharacters(in: .whitespacesAndNewlines)
                    .prefix(MacRoutineEditorModel.maximumPromptLength)
            ),
            botId: botId.trimmingCharacters(in: .whitespacesAndNewlines),
            runOn: runOn,
            enabled: enabled,
            schedule: schedule(),
            durationMinutes: min(
                max(durationMinutes, MacRoutineEditorModel.minimumDurationMinutes),
                MacRoutineEditorModel.maximumDurationMinutes
            )
        )
    }

    // MARK: - The schedule helpers

    /// The wall-clock time of a date, as `HH:mm` in the given zone.
    public static func clockTime(_ date: Date, in timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    /// A short description of when a routine runs, for the window's list.
    public static func summary(for schedule: RoutineSchedule) -> String {
        switch schedule.type {
        case .once:
            guard let at = schedule.at else { return "One time · date unavailable" }
            let date = Date(timeIntervalSince1970: at / 1_000)
            return "One time · " + date.formatted(date: .abbreviated, time: .shortened)
        case .unknown:
            return "Newer schedule"
        case .daily:
            break
        }
        let days = schedule.weekdays ?? []
        let dayText: String
        if days.count == 7 {
            dayText = "Every day"
        } else if days == [1, 2, 3, 4, 5] {
            dayText = "Weekdays"
        } else {
            dayText = days.compactMap { index in
                (0..<7).contains(index) ? String(dayNames[index].prefix(3)) : nil
            }.joined(separator: ", ")
        }
        let zoneText = schedule.timeZone ?? "paired computer zone"
        return "\(dayText) at \(schedule.time ?? "—") · \(zoneText)"
    }
}
#endif
