import SwiftUI
import CompanionCore

/// The routine list follows the host whose fleet is open in this window.
struct MacRoutinesView: View {
    private struct ScheduledRow {
        let routine: Routine
        let target: MacRoutineList.Target
    }

    private struct SelectedRun {
        let run: RoutineRun
        let target: MacRoutineList.Target
    }

    private enum Action { case toggle, run, delete }

    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var showsHistory = false
    @State private var runOperation: UUID?
    @State private var runToCancel: SelectedRun?
    @State private var routineToDelete: ScheduledRow?
    @State private var working: [String: UUID] = [:]
    @State private var notice: String?
    @State private var failure: String?

    var body: some View {
        let target = session.routineListTarget
        let list = session.displayedRoutineList
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(target?.source == .native ? "Saved Routines" : "Routines")
                    .font(.headline)
                Spacer()
                if let target, target.source == .harness {
                    Picker("Show", selection: $showsHistory) {
                        Text("Routines").tag(false)
                        Text("Run History").tag(true)
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .disabled(runOperation != nil)
                    .fixedSize()
                    if showsHistory {
                        Button("Refresh", systemImage: "arrow.clockwise") {
                            failure = nil
                            notice = nil
                            Task { await session.loadRoutines(for: target) }
                        }
                        .disabled(list.isLoading || runOperation != nil)
                    } else {
                        Button("New Routine…") { session.presentNewRoutine(on: target) }
                            .help("Make a new routine for this fleet")
                    }
                }
            }

            if target?.source == .native {
                Text("These definitions are saved on This Mac.\u{00A0} Scheduling and Run Now are available on a BotFleet Server.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let target {
                if showsHistory, target.source == .harness {
                    runHistory(list, on: target)
                } else {
                    listContent(list, on: target)
                }
                if let failure = list.failure {
                    Label(failure, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Retry") { Task { await session.loadRoutines(for: target) } }
                }
            } else {
                emptyMessage("Connect to view routines.")
            }

            if let notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Done", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .help("Close the routine list")
            }
        }
        .padding(20)
        .frame(width: 560)
        .focusedSceneValue(\.showChatsAndThreads, {
            guard session.canReturnFromRoutineList, routineToDelete == nil, working.isEmpty else { return }
            dismiss()
        })
        .task(id: target) {
            if let target { await session.loadRoutines(for: target) }
        }
        .onChange(of: target) { _, _ in
            routineToDelete = nil
            runToCancel = nil
            working.removeAll()
            showsHistory = false
            runOperation = nil
            notice = nil
            failure = nil
        }
        .alert(
            "Cancel This Run?",
            isPresented: Binding(
                get: { runToCancel != nil },
                set: { if !$0 { runToCancel = nil } }
            ),
            presenting: runToCancel
        ) { selected in
            Button("Cancel Run", role: .destructive) { cancelRun(selected) }
            Button("Keep Run", role: .cancel) {}
        } message: { selected in
            let name = selected.run.routineName
            if selected.run.status == "queued" {
                Text("Remove this run of \(name) from the queue?\u{00A0} Its schedule will stay in place.")
            } else {
                Text("Stop this run of \(name) and close any open approvals in its conversation?\u{00A0} Its schedule will stay in place.")
            }
        }
        .sheet(item: $session.routineEditor) { target in
            MacRoutineEditorSheet(target: target)
        }
        .confirmationDialog(
            "Delete \(routineToDelete?.routine.name ?? "this routine")?",
            isPresented: Binding(
                get: { routineToDelete != nil },
                set: { if !$0 { routineToDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Routine", role: .destructive) {
                guard let row = routineToDelete else { return }
                routineToDelete = nil
                Task { await perform(.delete, row: row) }
            }
        } message: {
            Text("The routine stops.\u{00A0} Its past run receipts stay in the harness.")
        }
    }

    @ViewBuilder
    private func listContent(_ list: MacRoutineList, on target: MacRoutineList.Target) -> some View {
        switch list.rows {
        case .saved(let definitions):
            if definitions.isEmpty {
                emptyMessage("No routines are saved on This Mac.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(definitions) { savedRow($0) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 320)
            }
        case .scheduled(let routines):
            if routines.isEmpty {
                emptyMessage("No routines yet.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(routines) { scheduledRow(.init(routine: $0, target: target)) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 320)
            }
        case nil:
            if list.failure == nil || list.isLoading {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading Routines")
            }
        }
    }

    @ViewBuilder
    private func runHistory(_ list: MacRoutineList, on target: MacRoutineList.Target) -> some View {
        if list.isLoading || (list.rows == nil && list.failure == nil) {
            ProgressView().controlSize(.small).accessibilityLabel("Loading Run History")
        } else if list.runs.isEmpty {
            if list.failure == nil { emptyMessage("No runs yet.") }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    let recentRuns = list.runs.prefix(50)
                    if list.runs.count > recentRuns.count {
                        Text("Showing the 50 most recent runs.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(recentRuns.indices, id: \.self) { index in
                        let run = recentRuns[index]
                        if index > 0 { Divider() }
                        runRow(run, list: list, on: target)
                            .id(run.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(target.generation)
            .frame(maxHeight: 320)
        }
    }

    private func runRow(_ run: RoutineRun, list: MacRoutineList, on target: MacRoutineList.Target) -> some View {
        let bot = session.state.bot(run.botId)?.name ?? "Bot Unavailable"
        let date = Date(timeIntervalSince1970: run.scheduledFor / 1_000)
        let trigger = run.manual ? "Manual" : (run.triggerSource?.capitalized ?? "Scheduled")
        let status = run.status == "waiting" ? "Needs You" : run.status.capitalized
        let location: String = switch RoutineRunLocation(rawValue: run.runOn) {
        case .bot: session.routineHostLabel
        case .cloud: "Cloud Desktop"
        case nil: "Location Unavailable"
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: run.routineName).fontWeight(.medium)
                Spacer()
                Text(verbatim: status)
                    .foregroundStyle(run.needsAcknowledgement ? Color.red : Color.secondary)
                if list.canCancel(run, on: target) {
                    Button("Cancel Run…", role: .destructive) {
                        runToCancel = SelectedRun(run: run, target: target)
                    }
                    .disabled(runOperation != nil)
                    .accessibilityLabel("Cancel Run of \(run.routineName)")
                } else if run.needsAcknowledgement {
                    Button("Mark Seen") { acknowledge(run, on: target) }
                        .disabled(runOperation != nil || !list.canAcknowledge(run, on: target))
                        .accessibilityLabel("Mark \(run.routineName) Seen")
                } else if run.seenAt != nil {
                    Label("Seen", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                }
            }
            Text(verbatim: "\(bot) · \(date.formatted(date: .abbreviated, time: .shortened)) · \(trigger) · \(location)")
                .font(.callout)
                .foregroundStyle(.secondary)
            if run.status == "waiting" {
                Text("This task is waiting for your answer.")
                    .foregroundStyle(.orange)
            }
            if session.canOpenRoutineRunConversation(run, on: target) {
                Button("Open Conversation", systemImage: "arrow.up.right.square") {
                    guard session.openRoutineRunConversation(run, on: target) else {
                        failure = "That conversation is no longer available."
                        return
                    }
                }
                .buttonStyle(.borderless)
            }
            if let error = run.error, !error.isEmpty {
                Text(verbatim: error).foregroundStyle(.red).textSelection(.enabled)
            }
            if let output = run.output, !output.isEmpty {
                DisclosureGroup("Output") {
                    Text(verbatim: output).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    private func cancelRun(_ selected: SelectedRun) {
        guard runOperation == nil, session.routineListTarget == selected.target else { return }
        let operation = UUID()
        runOperation = operation
        failure = nil
        notice = nil
        Task {
            defer { if runOperation == operation { runOperation = nil } }
            do {
                try await session.cancelSelectedRoutineRun(selected.run, on: selected.target)
                guard runOperation == operation, session.routineListTarget == selected.target else { return }
                notice = selected.run.status == "queued"
                    ? "Cancelled the selected run of \(selected.run.routineName)."
                    : "The scheduler cancelled the selected run of \(selected.run.routineName).\u{00A0} The conversation may still be running."
            } catch {
                guard runOperation == operation, session.routineListTarget == selected.target else { return }
                failure = error.localizedDescription
            }
        }
    }

    private func acknowledge(_ run: RoutineRun, on target: MacRoutineList.Target) {
        guard runOperation == nil, session.routineListTarget == target else { return }
        let operation = UUID()
        runOperation = operation
        failure = nil
        notice = nil
        Task {
            defer { if runOperation == operation { runOperation = nil } }
            do {
                try await session.acknowledgeRoutineRun(run, on: target)
                guard runOperation == operation, session.routineListTarget == target else { return }
                notice = "Marked \(run.routineName) seen."
            } catch {
                guard runOperation == operation, session.routineListTarget == target else { return }
                failure = error.localizedDescription
            }
        }
    }

    private func emptyMessage(_ text: String) -> some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
    }

    private func savedRow(_ definition: MacSavedRoutineDefinition) -> some View {
        let bot = session.state.bot(definition.botId)?.name ?? "Bot Unavailable"
        let schedule = definition.schedule.map { MacRoutineEditorModel.summary(for: $0) } ?? "Schedule Details Unavailable"
        return VStack(alignment: .leading, spacing: 4) {
            Text(definition.name)
                .font(.body.weight(.medium))
            Text("\(bot) · \(schedule)")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(definition.savedEnabled ? "Saved as Enabled" : "Saved as Disabled")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let prompt = definition.prompt, !prompt.isEmpty {
                DisclosureGroup("Prompt") {
                    Text(verbatim: prompt)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                }
                .font(.callout)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func scheduledRow(_ row: ScheduledRow) -> some View {
        let routine = row.routine
        let bot = session.state.bot(routine.botId)
        let canToggle = routine.canToggle()
        let busy = working[routine.id] != nil
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(routine.name)
                    .font(.body.weight(.medium))
                Text("\(bot?.name ?? "Deleted bot") · \(MacRoutineEditorModel.summary(for: routine.schedule)) · \(runLocation(for: routine))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if !routine.enabled {
                Image(systemName: canToggle ? "pause.circle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(canToggle ? Color.orange : Color.secondary)
                    .help(canToggle ? "Paused" : "Completed")
                    .accessibilityLabel(canToggle ? "Paused" : "Completed")
            }
            Button(routine.enabled ? "Pause" : "Resume") {
                Task { await perform(.toggle, row: row) }
            }
            .disabled(!canToggle || busy)
            .help(canToggle ? "Stop this routine from running on its schedule" : "This routine has already run")
            Button("Run Now") {
                Task { await perform(.run, row: row) }
            }
            .disabled(busy)
            .help("Start this routine now")
            Button("Edit…") { session.presentRoutineEditor(routine, on: row.target) }
                .disabled(busy)
                .help("Change what this routine does and when it runs")
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            Button("Delete…", role: .destructive) { routineToDelete = row }
                .disabled(busy)
        }
    }

    private func runLocation(for routine: Routine) -> String {
        routine.runOn == MacRoutineEditorModel.cloudRunOn ? "Cloud desktop" : session.routineHostLabel
    }

    private func perform(_ action: Action, row: ScheduledRow) async {
        let routine = row.routine
        guard session.routineListTarget == row.target, working[routine.id] == nil else { return }
        let operation = UUID()
        working[routine.id] = operation
        defer {
            if working[routine.id] == operation { working[routine.id] = nil }
        }
        do {
            let message: String
            switch action {
            case .toggle:
                try await session.setRoutineEnabled(routine, enabled: !routine.enabled, on: row.target)
                message = routine.enabled ? "Paused \(routine.name)." : "Resumed \(routine.name)."
            case .run:
                try await session.runRoutineNow(routine, on: row.target)
                message = "Started \(routine.name)."
            case .delete:
                try await session.deleteRoutine(routine, on: row.target)
                message = "Deleted \(routine.name)."
            }
            guard !Task.isCancelled, session.routineListTarget == row.target else { return }
            notice = message
            failure = nil
        } catch {
            guard !Task.isCancelled, session.routineListTarget == row.target else { return }
            notice = nil
            failure = error.localizedDescription
        }
    }
}
