import SwiftUI
import CompanionCore

/// The Mac window's webhook editor.
///
/// The desktop app has had this form; the Mac window had none.  The fields,
/// the rules and the harness routes are the desktop's, so a webhook changed
/// on either one reads the same on the other.
///
/// There is no way to make a webhook here.  The harness hands back a secret
/// when one is created, and this window never asks for one.
struct MacWebhookEditorSheet: View {
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var model: MacWebhookEditorModel
    @State private var isSaving = false
    @State private var failure: String?

    let target: MacWebhookEditorTarget

    init(target: MacWebhookEditorTarget) {
        self.target = target
        _model = State(initialValue: target.model)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Webhook")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            Form {
                Section("Work") {
                    TextField("Webhook name", text: $model.name, prompt: Text(suggestedName))
                        .help("The name this webhook is listed under")
                    Picker("Bot", selection: $model.botId) {
                        Text("Choose a bot").tag("")
                        ForEach(session.state.bots.filter { $0.hidden != true }) { bot in
                            Text(bot.name).tag(bot.id)
                        }
                    }
                    .help("The bot whose work starts")
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Handling rule")
                        TextEditor(text: $model.prompt)
                            .font(.body)
                            .frame(height: 92)
                            .accessibilityLabel("Webhook Handling Rule")
                            .help("What the bot should do with each request")
                        Text("Optional.\u{00A0} A request may carry its own task instead.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Where does it run?") {
                    Picker("Run location", selection: $model.runOn) {
                        Text(session.routineHostLabel).tag(MacWebhookEditorModel.botRunOn)
                        //  The cloud desktop is offered only where the harness
                        //  has one, the way the phone decides it;  a webhook
                        //  that already runs there keeps its choice.
                        if cloudSelectable {
                            Text("Cloud desktop").tag(MacWebhookEditorModel.cloudRunOn)
                        }
                        if model.runOn != MacWebhookEditorModel.botRunOn
                            && model.runOn != MacWebhookEditorModel.cloudRunOn {
                            Text(session.routineHostLabel).tag(model.runOn)
                        }
                    }
                    .help("Where the bot's work runs")
                }

                Section("Requests") {
                    TextField("Event types", text: $model.eventTypesText)
                        .help("Comma-separated event names this webhook accepts;  leave it empty to accept every event")
                    TextField("Wait between activations (minutes)", text: $model.minGapMinutesText)
                        .help("How long the webhook stays quiet after it runs, from 0 to \(MacWebhookEditorModel.maximumMinGapMinutesText) minutes")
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
                        .accessibilityLabel("Saving Webhook")
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .help("Close the form and discard its edits")
                    .disabled(isSaving)
                Button("Save Webhook", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .help("Apply these changes to the webhook")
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
        .task { await session.loadRoutineRunAvailability() }
    }

    /// Whether the cloud desktop can be chosen:  the harness must have a
    /// configured Box agent, and a webhook that already runs there keeps its
    /// choice.  Until the answer is read, only an existing cloud webhook is
    /// offered, so a save can never name a desktop that is not there.
    private var cloudSelectable: Bool {
        let current = RoutineRunLocation(rawValue: model.runOn) ?? .bot
        return session.routineRunAvailability?.canSelect(.cloud, preserving: current) ?? (current == .cloud)
    }

    /// The name the empty field shows as its placeholder.
    private var suggestedName: String {
        model.suggestedName(botName: session.state.bot(model.botId)?.name ?? "")
    }

    private func save() {
        guard !isSaving, model.problem == nil else { return }
        isSaving = true
        failure = nil
        Task { @MainActor in
            defer { isSaving = false }
            do {
                try await session.saveWebhook(model.input(), target: target)
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

/// Why a webhook action could not reach the harness.
enum MacWebhookActionError: LocalizedError {
    case unavailable, connectionChanged, rowUnavailable, busy, waitingForARequest

    var errorDescription: String? {
        switch self {
        case .unavailable:
            return "Connect to a BotFleet Server to manage webhooks."
        case .connectionChanged:
            return "The connection changed.\u{00A0} Open the webhooks again."
        case .rowUnavailable:
            return "This webhook is no longer in the list.\u{00A0} Refresh Webhooks and try again."
        case .busy:
            return "This webhook already has an action in progress."
        case .waitingForARequest:
            return MacWebhook.waitingForARequest
        }
    }
}

/// What the editor sheet is editing, and the connection it belongs to.
///
/// The sheet is bound to the exact hosted panel that supplied its row.
struct MacWebhookEditorTarget: Identifiable {
    let id = UUID()
    let connection: MacAutomationPanelTarget
    var webhook: MacWebhook

    /// The form this sheet opens with.
    var model: MacWebhookEditorModel {
        MacWebhookEditorModel.editing(webhook)
    }
}
