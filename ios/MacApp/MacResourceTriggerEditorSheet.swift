import SwiftUI
import CompanionCore

/// The Mac window's resource trigger editor.
///
/// The desktop app has had this form; the Mac window had none.  The fields,
/// the rules and the harness routes are the desktop's, so a trigger made on
/// either one reads the same on the other.
struct MacResourceTriggerEditorSheet: View {
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var model: MacResourceTriggerEditorModel
    @State private var isSaving = false
    @State private var failure: String?

    let target: MacResourceTriggerEditorTarget

    init(target: MacResourceTriggerEditorTarget) {
        self.target = target
        _model = State(initialValue: target.model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(target.trigger == nil ? "New Resource Trigger" : "Edit Resource Trigger")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            Form {
                Section("Work") {
                    TextField("Trigger name", text: $model.name, prompt: Text(suggestedName))
                        .help("The name this trigger is listed under")
                    Picker("Bot", selection: $model.botId) {
                        Text("Choose a bot").tag("")
                        ForEach(session.state.bots.filter { $0.hidden != true }) { bot in
                            Text(bot.name).tag(bot.id)
                        }
                    }
                    .onChange(of: model.botId) { _, _ in fillSuggestedName() }
                    .help("The bot whose work starts")
                    VStack(alignment: .leading, spacing: 5) {
                        Text("What should the bot do?")
                        TextEditor(text: $model.prompt)
                            .font(.body)
                            .frame(height: 92)
                            .accessibilityLabel("Trigger Prompt")
                            .help("Say what the bot should do when this trigger fires")
                    }
                }

                Section("Watch") {
                    Picker("Metric", selection: $model.metric) {
                        ForEach(MacResourceMetric.all, id: \.self) { metric in
                            Text(MacResourceMetric.label(metric)).tag(metric)
                        }
                    }
                    .help("The number on \(session.routineHostLabel) the trigger watches")
                    Picker("When", selection: $model.cmp) {
                        Text(MacResourceTrigger.comparisonText("below")).tag("below")
                        Text(MacResourceTrigger.comparisonText("above")).tag("above")
                    }
                    .help("Which side of the line counts as a problem")
                    TextField("Threshold", text: $model.thresholdText)
                        .help("The line the trigger watches for")
                    TextField("Cooldown (minutes)", text: $model.cooldownMinutesText)
                        .help("How long the harness waits before it fires this trigger again")
                }

                Section("Where does it run?") {
                    Picker("Run location", selection: $model.runOn) {
                        Text(session.routineHostLabel).tag(MacResourceTriggerEditorModel.botRunOn)
                        //  The cloud desktop is offered only where the harness
                        //  has one, the way the phone decides it;  a trigger
                        //  that already runs there keeps its choice.
                        if cloudSelectable {
                            Text("Cloud desktop").tag(MacResourceTriggerEditorModel.cloudRunOn)
                        }
                        if model.runOn != MacResourceTriggerEditorModel.botRunOn
                            && model.runOn != MacResourceTriggerEditorModel.cloudRunOn {
                            Text(session.routineHostLabel).tag(model.runOn)
                        }
                    }
                    .help("Where the bot's work runs")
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
                        .accessibilityLabel("Saving Resource Trigger")
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .help("Close the form and discard its edits")
                    .disabled(isSaving)
                Button(target.trigger == nil ? "Create Trigger" : "Save Trigger", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .help(target.trigger == nil ? "Make this trigger" : "Apply these changes to the trigger")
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
            fillSuggestedName()
        }
        .task { await session.loadRoutineRunAvailability() }
    }

    /// Whether the cloud desktop can be chosen:  the harness must have a
    /// configured Box agent, and a trigger that already runs there keeps its
    /// choice.  Until the answer is read, only an existing cloud trigger is
    /// offered, so a save can never name a desktop that is not there.
    private var cloudSelectable: Bool {
        let current = RoutineRunLocation(rawValue: model.runOn) ?? .bot
        return session.routineRunAvailability?.canSelect(.cloud, preserving: current) ?? (current == .cloud)
    }

    /// The name the empty field shows as its placeholder.  The rule that
    /// decides whether to fill it in lives in the model.
    private var suggestedName: String {
        model.suggestedName(botName: session.state.bot(model.botId)?.name ?? "")
    }

    /// The window names the trigger after the bot it starts, the way the
    /// desktop does, but only while the person has not written a name.
    private func fillSuggestedName() {
        model = model.withSuggestedName(botName: session.state.bot(model.botId)?.name ?? "")
    }

    private func save() {
        guard !isSaving, model.problem == nil else { return }
        isSaving = true
        failure = nil
        Task { @MainActor in
            defer { isSaving = false }
            do {
                try await session.saveResourceTrigger(model.input(), target: target)
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

/// Why a resource trigger action could not reach the harness.
enum MacResourceTriggerActionError: LocalizedError {
    case unavailable, connectionChanged, rowUnavailable, busy

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Connect to a BotFleet Server to manage resource triggers."
        case .connectionChanged:
            return "The connection changed.\u{00A0} Open the resource triggers again."
        case .rowUnavailable:
            return "This resource trigger is no longer in the list.\u{00A0} Refresh Resource Triggers and try again."
        case .busy:
            return "This resource trigger already has an action in progress."
        }
    }
}

/// What the editor sheet is editing, and the connection it belongs to.
///
/// The sheet is bound to the exact hosted panel that opened it.
struct MacResourceTriggerEditorTarget: Identifiable {
    let id = UUID()
    let connection: MacAutomationPanelTarget
    var trigger: MacResourceTrigger?

    /// The form this sheet opens with.
    var model: MacResourceTriggerEditorModel {
        if let trigger { return .editing(trigger) }
        return .blank()
    }
}
