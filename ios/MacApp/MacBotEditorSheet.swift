import SwiftUI
import CompanionCore

struct MacBotEditorSheet: View {
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameIsFocused: Bool
    @State private var name: String
    @State private var title: String
    @State private var description: String
    @State private var notifications: Bool
    @State private var isSaving = false
    @State private var failure: String?

    let target: MacBotEditorTarget

    init(target: MacBotEditorTarget) {
        self.target = target
        _name = State(initialValue: target.bot?.name ?? "")
        _title = State(initialValue: target.bot?.title ?? "")
        _description = State(initialValue: target.bot?.description ?? "")
        _notifications = State(initialValue: target.bot?.notifications ?? false)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(target.bot == nil ? "New Bot" : "Bot Settings")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            Form {
                TextField("Name", text: $name, prompt: Text("Bot name"))
                    .focused($nameIsFocused)
                    .help("Choose the name shown in the sidebar and conversations")
                if target.bot != nil {
                    TextField("Title", text: $title, prompt: Text("Optional"))
                        .help("Describe the bot’s role in a short title")
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Description")
                        TextEditor(text: $description)
                            .font(.body)
                            .frame(height: 92)
                            .accessibilityLabel("Bot Description")
                            .help("Describe what the bot does")
                    }
                    Toggle("Notifications", isOn: $notifications)
                        .help("Allow notifications for this bot")
                }
            }
            .formStyle(.grouped)
            .disabled(isSaving)
            .frame(height: target.bot == nil ? 82 : 280)

            if let message = failure ?? validationMessage {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                if isSaving {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Saving Bot")
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .help("Close the form and discard its edits")
                    .keyboardShortcut(.cancelAction)
                    .disabled(isSaving)
                Button(target.bot == nil ? "Create Bot" : "Save Settings", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .help(target.bot == nil ? "Create this bot and open its conversation" : "Apply these changes to the bot")
                    .disabled(isSaving || trimmedName.isEmpty || validationMessage != nil)
            }
        }
        .padding(20)
        .frame(width: 460)
        .interactiveDismissDisabled(isSaving)
        .onAppear { nameIsFocused = true }
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var validationMessage: String? {
        if target.bot?.name != name, trimmedName.utf16.count > 100 { return "Name must be 100 characters or fewer." }
        if target.bot?.title != title, title.utf16.count > 200 { return "Title must be 200 characters or fewer." }
        if target.bot?.description != description, description.utf16.count > 4_000 {
            return "Description must be 4,000 characters or fewer."
        }
        return nil
    }

    private func save() {
        guard !isSaving, !trimmedName.isEmpty, validationMessage == nil else { return }
        failure = nil
        isSaving = true
        Task { @MainActor in
            defer { isSaving = false }
            do {
                if let bot = target.bot {
                    let patch = BotProfilePatch(
                        name: name == bot.name ? nil : trimmedName,
                        title: title == bot.title ? nil : title,
                        description: description == bot.description ? nil : description,
                        notifications: notifications == bot.notifications ? nil : notifications
                    )
                    if patch.name != nil || patch.title != nil || patch.description != nil || patch.notifications != nil {
                        try await session.saveBotSettings(patch, target: target)
                    }
                } else {
                    try await session.createBot(name: trimmedName, target: target)
                }
                dismiss()
            } catch {
                failure = error.localizedDescription
            }
        }
    }
}

struct MacBotEditorTarget: Identifiable {
    let id = UUID()
    let generation: UUID
    var bot: Bot?
}

struct MacBotDeletionTarget {
    let generation: UUID
    var bot: Bot
}

enum MacBotActionError: LocalizedError {
    case connectionChanged, botUnavailable, creationInProgress

    var errorDescription: String? {
        switch self {
        case .connectionChanged: return "The connection changed.\u{00A0} Open the bot controls again."
        case .botUnavailable: return "This bot is no longer on the selected fleet."
        case .creationInProgress: return "A bot is already being created."
        }
    }
}
