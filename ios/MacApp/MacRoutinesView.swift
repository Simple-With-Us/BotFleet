import SwiftUI
import CompanionCore

/// Fleet › Routines…:  the routines of the host the window shows (BF-2769).
///
/// The Mac window could not list, make, edit, pause or delete a routine;
/// only the phone could.  This is the Mac's copy of that screen:  the same
/// fields, the same rules, and the same harness routes.
struct MacRoutinesView: View {
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var routineToDelete: Routine?
    @State private var workingId: String?
    @State private var notice: String?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Routines")
                    .font(.headline)
                Spacer()
                Button("New Routine…") { session.presentNewRoutine() }
                    .disabled(!session.canManageRoutines)
                    .help("Make a new routine for this fleet")
            }

            if session.isLoadingRoutines && session.routines.isEmpty {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading Routines")
            } else if session.routines.isEmpty {
                Text("No routine yet.\u{00A0} A routine runs bot work on a schedule.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(session.routines) { routine in
                            row(for: routine)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 320)
            }

            if let notice {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let message = failure ?? session.routineActionErrorMessage {
                Label(message, systemImage: "exclamationmark.circle")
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
        //  A window that moves to another host reads that host's routines,
        //  so an open sheet never keeps showing the fleet it left.
        .task(id: session.shownHost) { await session.loadRoutines() }
        .sheet(item: $session.routineEditor) { target in
            MacRoutineEditorSheet(target: target)
        }
        .confirmationDialog(
            "Delete \(routineToDelete?.name ?? "this routine")?",
            isPresented: Binding(
                get: { routineToDelete != nil },
                set: { if !$0 { routineToDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Routine", role: .destructive) {
                guard let routine = routineToDelete else { return }
                routineToDelete = nil
                Task { await delete(routine) }
            }
        } message: {
            Text("The routine stops.\u{00A0} Its past run receipts stay in the harness.")
        }
    }

    /// One routine:  what it is, when it runs, and what can be done to it.
    private func row(for routine: Routine) -> some View {
        let bot = session.state.bot(routine.botId)
        let canToggle = routine.canToggle()
        let working = workingId == routine.id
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
                Task { await toggle(routine) }
            }
            .disabled(!canToggle || working)
            .help(canToggle ? "Stop this routine from running on its schedule" : "This routine has already run")
            Button("Run Now") {
                Task { await runNow(routine) }
            }
            .disabled(working)
            .help("Start this routine now")
            Button("Edit…") { session.presentRoutineEditor(routine) }
                .disabled(working)
                .help("Change what this routine does and when it runs")
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .contextMenu {
            Button("Delete…", role: .destructive) { routineToDelete = routine }
        }
    }

    /// Where a routine runs:  a cloud desktop, or the computer the window
    /// shows -- which is a server's own setup when a server is shown.
    private func runLocation(for routine: Routine) -> String {
        routine.runOn == MacRoutineEditorModel.cloudRunOn ? "Cloud desktop" : session.routineHostLabel
    }

    private func toggle(_ routine: Routine) async {
        workingId = routine.id
        defer { workingId = nil }
        do {
            try await session.setRoutineEnabled(routine, enabled: !routine.enabled)
            notice = routine.enabled ? "Paused \(routine.name)." : "Resumed \(routine.name)."
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func runNow(_ routine: Routine) async {
        workingId = routine.id
        defer { workingId = nil }
        do {
            try await session.runRoutineNow(routine)
            notice = "Started \(routine.name)."
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func delete(_ routine: Routine) async {
        workingId = routine.id
        defer { workingId = nil }
        do {
            try await session.deleteRoutine(routine)
            notice = "Deleted \(routine.name)."
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }
}
