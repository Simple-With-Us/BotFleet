import SwiftUI
import CompanionCore

/// Fleet › Resource Triggers…:  the resource triggers of the host the window
/// shows.
///
/// A resource trigger watches one number on that computer and starts a bot's
/// work when the number crosses the line the person set.  This is the Mac
/// window's copy of the screen the desktop app has:  the same fields, the
/// same rules, and the same harness routes.
struct MacResourceTriggersView: View {
    @EnvironmentObject private var session: MacSession

    var body: some View {
        if let target = session.resourceTriggerPanelTarget {
            MacHostedResourceTriggersView(target: target)
                .id(target.generation)
        } else {
            MacAutomationUnavailableView(
                title: "Resource Triggers",
                message: "Connect to a BotFleet Server to manage resource triggers."
            )
        }
    }
}

private struct MacHostedResourceTriggersView: View {
    let target: MacAutomationPanelTarget
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var triggerToDelete: MacResourceTrigger?
    @State private var working: Set<String> = []
    @State private var notice: String?
    @State private var failure: String?

    /// Whether a new trigger can be started at all:  a harness is connected
    /// and the fleet has a bot to start.  The desktop app disables the button
    /// in the same case rather than opening a form that cannot be saved.
    private var canStartANewTrigger: Bool {
        session.resourceTriggerPanelTarget == target && session.state.bots.contains { $0.hidden != true }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Resource Triggers")
                    .font(.headline)
                Spacer()
                Button("New Trigger…") { session.presentNewResourceTrigger(on: target) }
                    .disabled(!canStartANewTrigger)
                    .help(canStartANewTrigger
                          ? "Make a new resource trigger for this fleet"
                          : "Create a bot first;  a trigger starts that bot's work")
            }

            Text("BotFleet checks \(session.routineHostLabel) every 30 seconds.\u{00A0} When disk, memory, or processor use crosses the line you set, it starts a fresh task for the bot you chose.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if (session.isLoadingResourceTriggers && session.resourceTriggers.isEmpty)
                || (!session.hasLoadedResourceTriggers(on: target) && session.resourceTriggerActionErrorMessage == nil) {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading Resource Triggers")
            } else if session.hasLoadedResourceTriggers(on: target) && session.resourceTriggers.isEmpty {
                Text("No resource trigger yet.\u{00A0} A trigger starts a bot's work when \(session.routineHostLabel) gets into trouble.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else if session.hasLoadedResourceTriggers(on: target) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(session.resourceTriggers) { trigger in
                            row(for: trigger)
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
            if let message = failure ?? session.resourceTriggerActionErrorMessage {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if session.resourceTriggerActionErrorMessage != nil {
                Button("Retry") { Task { await session.loadResourceTriggers(on: target) } }
            }

            HStack {
                Spacer()
                Button("Done", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .help("Close the resource trigger list")
            }
        }
        .padding(20)
        .frame(width: 560)
        .task { await session.loadResourceTriggers(on: target) }
        .sheet(item: $session.resourceTriggerEditor) { target in
            MacResourceTriggerEditorSheet(target: target)
        }
        .confirmationDialog(
            "Delete \(triggerToDelete?.name ?? "this trigger")?",
            isPresented: Binding(
                get: { triggerToDelete != nil },
                set: { if !$0 { triggerToDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Delete Trigger", role: .destructive) {
                guard let trigger = triggerToDelete else { return }
                triggerToDelete = nil
                Task { await delete(trigger) }
            }
        } message: {
            Text("The trigger stops.\u{00A0} Its past run receipts stay in the harness.")
        }
    }

    /// One trigger:  what it watches, and what can be done to it.
    private func row(for trigger: MacResourceTrigger) -> some View {
        let bot = session.state.bot(trigger.botId)
        let isWorking = working.contains(trigger.id)
        let nowText = trigger.lastValue.map { " · Now \(MacResourceTrigger.numberText($0))" } ?? ""
        return HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(trigger.name)
                    .font(.body.weight(.medium))
                Text("\(bot?.name ?? "Deleted bot") · \(trigger.conditionText) · \(runLocation(for: trigger))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Last Run: \(trigger.lastRunText())\(nowText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if !trigger.enabled {
                Image(systemName: "pause.circle.fill")
                    .foregroundStyle(Color.orange)
                    .help("Paused")
                    .accessibilityLabel("Paused")
            }
            Button(trigger.enabled ? "Pause" : "Resume") {
                Task { await toggle(trigger) }
            }
            .disabled(isWorking)
            .help(trigger.enabled ? "Stop this trigger from firing" : "Let this trigger fire again")
            Button("Edit…") {
                failure = nil
                session.presentResourceTriggerEditor(trigger, on: target)
            }
                .disabled(isWorking)
                .help("Change what this trigger watches and what it does")
            Button("Delete…", role: .destructive) { triggerToDelete = trigger }
                .disabled(isWorking)
                .help("Remove this trigger")
        }
        .padding(10)
        .background(Color.secondary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    /// Where the bot's work runs:  a cloud desktop, or the computer the
    /// window shows -- which is a server's own setup when a server is shown.
    private func runLocation(for trigger: MacResourceTrigger) -> String {
        trigger.runOn == MacResourceTriggerEditorModel.cloudRunOn ? "Cloud desktop" : session.routineHostLabel
    }

    private func toggle(_ trigger: MacResourceTrigger) async {
        guard working.insert(trigger.id).inserted else { return }
        defer { working.remove(trigger.id) }
        do {
            try await session.setResourceTriggerEnabled(trigger, enabled: !trigger.enabled, on: target)
            notice = trigger.enabled ? "Paused \(trigger.name)." : "Resumed \(trigger.name)."
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }

    private func delete(_ trigger: MacResourceTrigger) async {
        guard working.insert(trigger.id).inserted else { return }
        defer { working.remove(trigger.id) }
        do {
            try await session.deleteResourceTrigger(trigger, on: target)
            notice = "Deleted \(trigger.name)."
            failure = nil
        } catch {
            failure = error.localizedDescription
        }
    }
}
