import SwiftUI
import CompanionCore

/// The Mac window's routine editor (BF-2769).
///
/// The phone has had this form since it shipped; the Mac window had none.
/// The fields, the rules and the harness routes are the phone's, so a
/// routine made on either one reads the same on the other.
struct MacRoutineEditorSheet: View {
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var model: MacRoutineEditorModel
    @State private var isSaving = false
    @State private var failure: String?

    let target: MacRoutineEditorTarget

    init(target: MacRoutineEditorTarget) {
        self.target = target
        _model = State(initialValue: target.model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(target.routine == nil ? "New Routine" : "Edit Routine")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            Form {
                Section("Work") {
                    TextField("Routine name", text: $model.name, prompt: Text("Standup summary"))
                        .help("The name this routine is listed under")
                    Picker("Bot", selection: $model.botId) {
                        Text("Choose a bot").tag("")
                        ForEach(session.state.bots.filter { $0.hidden != true }) { bot in
                            Text(bot.name).tag(bot.id)
                        }
                    }
                    .help("The bot that does this work")
                    VStack(alignment: .leading, spacing: 5) {
                        Text("What should the bot do?")
                        TextEditor(text: $model.prompt)
                            .font(.body)
                            .frame(height: 92)
                            .accessibilityLabel("Routine Prompt")
                            .help("Say what the bot should do when this routine runs")
                    }
                    Stepper(
                        "Allow up to \(model.durationMinutes) minutes",
                        value: $model.durationMinutes,
                        in: MacRoutineEditorModel.minimumDurationMinutes...MacRoutineEditorModel.maximumDurationMinutes,
                        step: 15
                    )
                    .help("How long one run of this routine may take")
                }

                Section("Where does it run?") {
                    Picker("Run location", selection: $model.runOn) {
                        Text(session.routineHostLabel).tag(MacRoutineEditorModel.botRunOn)
                        //  The cloud desktop is offered only where the harness
                        //  has one, the way the phone decides it;  a routine
                        //  that already runs there keeps its choice.
                        if cloudSelectable {
                            Text("Cloud desktop").tag(MacRoutineEditorModel.cloudRunOn)
                        }
                        if model.runOn != MacRoutineEditorModel.botRunOn
                            && model.runOn != MacRoutineEditorModel.cloudRunOn {
                            Text(session.routineHostLabel).tag(model.runOn)
                        }
                    }
                    .help("Where the bot's work runs")
                }

                Section("Schedule") {
                    Picker("Repeats", selection: $model.kind) {
                        if model.kind == .unknown {
                            Text("Newer schedule").tag(RoutineSchedule.Kind.unknown)
                                .selectionDisabled()
                        }
                        Text("One time").tag(RoutineSchedule.Kind.once)
                        Text("Selected days").tag(RoutineSchedule.Kind.daily)
                    }
                    if model.kind == .once {
                        DatePicker("Run", selection: $model.onceAt, in: Date()...)
                    } else if model.kind == .daily {
                        DatePicker("Time", selection: $model.dailyTime, displayedComponents: .hourAndMinute)
                            .environment(\.timeZone, model.editorTimeZone)
                        LabeledContent("Time zone", value: model.timeZone ?? TimeZone.current.identifier)
                        HStack(spacing: 6) {
                            ForEach(0..<7, id: \.self) { day in
                                Button(MacRoutineEditorModel.dayLetters[day]) {
                                    if model.weekdays.contains(day) {
                                        model.weekdays.remove(day)
                                    } else {
                                        model.weekdays.insert(day)
                                    }
                                }
                                .buttonStyle(.bordered)
                                .tint(model.weekdays.contains(day) ? Color.accentColor : Color.secondary)
                                .accessibilityLabel(MacRoutineEditorModel.dayNames[day])
                            }
                        }
                    } else {
                        Label(
                            "This routine uses a schedule added by a newer BotFleet. Choose One time or Selected days before saving.",
                            systemImage: "exclamationmark.triangle"
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(isSaving)
            .frame(height: 470)

            if let message = failure ?? model.problem {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Saving Routine")
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .help("Close the form and discard its edits")
                    .disabled(isSaving)
                Button(target.routine == nil ? "Create Routine" : "Save Routine", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .help(target.routine == nil ? "Make this routine" : "Apply these changes to the routine")
                    .disabled(isSaving || model.problem != nil)
            }
        }
        .padding(20)
        .frame(width: 520)
        .interactiveDismissDisabled(isSaving)
        .onAppear {
            if model.botId.isEmpty {
                model.botId = session.state.bots.first(where: { $0.hidden != true })?.id ?? ""
            }
        }
        .task { await session.loadRoutineRunAvailability(for: target.connection) }
    }

    /// Whether the cloud desktop can be chosen:  the harness must have a
    /// configured Box agent, and a routine that already runs there keeps its
    /// choice.  Until the answer is read, only an existing cloud routine is
    /// offered, so a save can never name a desktop that is not there.
    private var cloudSelectable: Bool {
        let current = RoutineRunLocation(rawValue: model.runOn) ?? .bot
        return session.routineRunAvailability?.canSelect(.cloud, preserving: current) ?? (current == .cloud)
    }

    private func save() {
        guard !isSaving, model.problem == nil else { return }
        isSaving = true
        failure = nil
        Task { @MainActor in
            defer { isSaving = false }
            do {
                try await session.saveRoutine(model.input(), target: target)
                await session.loadRoutines(for: target.connection)
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

/// Why a routine action could not reach the harness.
enum MacRoutineActionError: LocalizedError {
    case unavailable, connectionChanged

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Connect to a BotFleet Server to manage routines."
        case .connectionChanged:
            return "The connection changed.\u{00A0} Open the routines again."
        }
    }
}

/// What the editor sheet is editing, and the connection it belongs to.
///
/// The generation fences the sheet:  a routine saved after the window moved
/// to another host is refused rather than written to the wrong fleet.
struct MacRoutineEditorTarget: Identifiable {
    let id = UUID()
    let connection: MacRoutineList.Target
    var routine: Routine?

    /// The form this sheet opens with.
    var model: MacRoutineEditorModel {
        if let routine { return .editing(routine) }
        return .blank()
    }
}
