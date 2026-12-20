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
    @State private var avatarCrop: AvatarCrop
    @State private var recolorable: AvatarRecolorable
    @State private var primaryModel: ModelSelection
    @State private var modelFallbacks: [ModelSelection]
    @State private var contextPolicy: String
    @State private var contextBudgetKind: String
    @State private var contextBudgetValueText: String
    @State private var nativeBackupModels: [BackupModelDraft]
    @State private var autoApprove: Bool
    @State private var autoReview: AutoReviewMode
    @State private var approvePeerComms: Bool
    @State private var bypassPermissions: Bool
    @State private var speakReplies: Bool
    @State private var computers: Set<String>
    @State private var cwd: String
    @State private var isSaving = false
    @State private var isShowingSkills = false
    @State private var isShowingMemory = false
    @State private var isShowingAvatarStudio = false
    @State private var canEditNativeModel = false
    @State private var failure: String?

    let target: MacBotEditorTarget

    private struct BackupModelDraft: Identifiable {
        let id = UUID()
        var model: String
    }

    init(target: MacBotEditorTarget) {
        self.target = target
        _name = State(initialValue: target.bot?.name ?? "")
        _title = State(initialValue: target.bot?.title ?? "")
        _description = State(initialValue: target.bot?.description ?? "")
        _notifications = State(initialValue: target.bot?.notifications ?? false)
        _avatarCrop = State(initialValue: target.bot?.avatarCrop ?? .mascot)
        _recolorable = State(initialValue: target.bot?.recolorable ?? .none)
        let saved = target.bot?.modelSelection
        _primaryModel = State(initialValue: saved ?? ModelSelection(instanceId: "", model: ""))
        _modelFallbacks = State(initialValue: saved?.fallbacks ?? [])
        _contextPolicy = State(initialValue: target.bot?.contextPolicy ?? "hybrid")
        _contextBudgetKind = State(initialValue: target.bot?.contextBudgetKind ?? "off")
        _contextBudgetValueText = State(initialValue: target.bot?.contextBudgetValue.map(String.init) ?? "")
        let backups = target.isNative ? (saved?.fallbacks ?? []) : []
        _nativeBackupModels = State(initialValue: backups.map { BackupModelDraft(model: $0.model) })
        _autoApprove = State(initialValue: target.bot?.autoApprove ?? false)
        _autoReview = State(initialValue: AutoReviewMode(stored: target.bot?.autoReview))
        _approvePeerComms = State(initialValue: target.bot?.approvePeerComms ?? false)
        _bypassPermissions = State(initialValue: target.bot?.bypassPermissions ?? false)
        _speakReplies = State(initialValue: target.bot?.speakReplies ?? false)
        _computers = State(initialValue: Set(target.bot?.computers ?? []))
        _cwd = State(initialValue: target.bot?.cwd ?? "")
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
                    Section("Avatar") {
                        if let bot = target.bot {
                            HStack(spacing: 12) {
                                if avatarCrop == .tvface {
                                    MacTVFaceAvatar(
                                        color: bot.color,
                                        state: "idle",
                                        size: 48,
                                        animated: true,
                                        companionBase: TVFaceOneFilePacks.companionBase(
                                            host: session.host,
                                            port: session.port
                                        )
                                    )
                                } else {
                                    MacBotAvatar(
                                        bot: bot,
                                        expression: .idle,
                                        size: 48,
                                        animated: avatarCrop == .animated
                                    )
                                }
                                VStack(alignment: .leading, spacing: 6) {
                                    Picker("Face", selection: $avatarCrop) {
                                        Text("Mascot").tag(AvatarCrop.mascot)
                                        Text("TV-Face").tag(AvatarCrop.tvface)
                                        if !target.isNative && (bot.avatarCrop == .animated || avatarCrop == .animated) {
                                            Text("Animated").tag(AvatarCrop.animated)
                                        }
                                    }
                                    .pickerStyle(.segmented)
                                    .help("TV-Face plays the one-file WebP pack; Mascot keeps the tinted SF Symbol")
                                    if !target.isNative && avatarCrop == .animated {
                                        Picker("Recoloring", selection: $recolorable) {
                                            Text("None").tag(AvatarRecolorable.none)
                                            Text("Shell").tag(AvatarRecolorable.shell)
                                            Text("Full").tag(AvatarRecolorable.full)
                                        }
                                        .pickerStyle(.segmented)
                                    }
                                    HStack(spacing: 8) {
                                        Text(avatarCrop == .tvface
                                              ? "Uses the same one-file packs as the web and iOS apps."
                                              : avatarCrop == .animated
                                                ? "Plays your uploaded one-file animated WebP pack."
                                                : "Uses the lightweight symbol in the sidebar.")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Button("Avatar Studio…") {
                                            isShowingAvatarStudio = true
                                        }
                                        .controlSize(.small)
                                    }
                                }
                            }
                        }
                    }
                    Section("Model") {
                        if let active = target.bot?.activeModelSelection,
                           active != target.bot?.modelSelection {
                            // The harness may have moved the bot onto
                            // another model, and the person should see which
                            // one is running rather than only the one saved.
                            Label("Running \(active.model) now", systemImage: "bolt.horizontal.circle")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if target.isNative {
                        if let bot = target.bot, bot.hidden != true, bot.off != true {
                            Section("Workspace on This Mac") {
                                Button("Bot Memory…", systemImage: "doc.text") {
                                    isShowingMemory = true
                                }
                            }
                        }
                        Section("Model on This Mac") {
                            LabeledContent("Engine", value: primaryModel.instanceId)
                            if canEditNativeModel {
                                TextField("Model ID", text: $primaryModel.model)
                                    .help("Use a model supported by this engine on your Mac.")
                            } else {
                                LabeledContent("Saved Model", value: primaryModel.model)
                            }
                            Text("Connect to a server to manage permissions, computers, voice and skills.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if canEditNativeBackups {
                            nativeBackupSection
                        } else if !(target.bot?.modelSelection.fallbacks ?? []).isEmpty {
                            Text("This bot’s saved model fallbacks are read-only on this Mac.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Section("Model") {
                            if let active = target.bot?.activeModelSelection,
                               active != target.bot?.modelSelection {
                                // The harness may have moved the bot onto
                                // another model, and the person should see which
                                // one is running rather than only the one saved.
                                Label("Running \(active.model) now", systemImage: "bolt.horizontal.circle")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                            }
                            MacModelSelectionFields(
                                selection: $primaryModel,
                                roster: session.modelInstances
                            )
                            MacTokenCeilingField(
                                title: "Limit Input Tokens",
                                help: "The most tokens this bot may read in one turn.",
                                tokens: $primaryModel.contextCap
                            )
                            MacTokenCeilingField(
                                title: "Limit Output Tokens",
                                help: "The most tokens this bot may write in one turn.",
                                tokens: $primaryModel.maxOutputTokens
                            )
                        }
                        ForEach(modelFallbacks.indices, id: \.self) { index in
                            Section("Fallback \(index + 1)") {
                                MacModelSelectionFields(
                                    selection: $modelFallbacks[index],
                                    roster: session.modelInstances
                                )
                                Button("Remove Fallback", role: .destructive) {
                                    modelFallbacks.remove(at: index)
                                }
                            }
                        }
                        if modelFallbacks.count < MacModelSettings.maximumFallbacks {
                            Section {
                                Button("Add Fallback", systemImage: "plus.circle") {
                                    modelFallbacks.append(defaultFallback())
                                }
                            }
                        }
                        Section("Execution & Safety") {
                            Toggle("Auto Approve", isOn: $autoApprove)
                                .disabled(computers.contains("local"))
                            Picker("Auto Review", selection: $autoReview) {
                                ForEach(AutoReviewMode.allCases, id: \.self) { mode in
                                    Text(mode.rawValue.capitalized).tag(mode)
                                }
                            }
                            Toggle("Approve Peer Comms", isOn: $approvePeerComms)
                            Toggle("Bypass Permissions", isOn: $bypassPermissions)
                                .disabled(computers.contains("local"))
                            if computers.contains("local") {
                                Text("Auto Approve and Bypass Permissions cannot be turned on for a bot that can use This Mac; the computer refuses that combination, so the save would be rejected.")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        Section("Computers & Workspace") {
                            Toggle("This Mac (local)", isOn: computerBinding("local"))
                            Toggle("Cloud Computer (cloud)", isOn: computerBinding("cloud"))
                            Toggle("Local VM (vm)", isOn: computerBinding("vm"))
                            TextField("Working Directory", text: $cwd, prompt: Text("/path/to/workspace"))
                        }
                        Section("Voice & Skills") {
                            Toggle("Speak Replies", isOn: $speakReplies)
                            if let bot = target.bot {
                                Text("Composio: \(bot.composio == true ? "Enabled" : "Manage in Settings › Resources")")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Button("Skills…", systemImage: "books.vertical") {
                                    isShowingSkills = true
                                }
                            }
                        }
                    }
                    if !target.isNative {
                    Section("Context & Compaction") {
                        Picker("Method", selection: $contextPolicy) {
                            Text("Hybrid (Recommended)").tag("hybrid")
                            Text("Summarize").tag("summarize")
                            Text("Cutoff").tag("cutoff")
                        }
                        Picker("Budget", selection: $contextBudgetKind) {
                            Text("Complete Exchanges").tag("exchanges")
                            Text("Off").tag("off")
                        }
                        if contextBudgetKind == "exchanges" {
                            TextField("Kept Exchanges", text: $contextBudgetValueText)
                        }
                    }
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(isSaving)
            .frame(height: target.bot == nil ? 82 : 460)

            if let message = target.isNative ? validationMessage ?? failure : failure ?? validationMessage {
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
        .sheet(isPresented: $isShowingMemory) {
            MacBotMemorySheet(target: target)
        }
        .sheet(isPresented: $isShowingSkills) {
            MacBotSkillsSheet(target: target)
        }
        .sheet(isPresented: $isShowingAvatarStudio) {
            MacAvatarStudioSheet(
                target: target,
                selectedCrop: $avatarCrop,
                selectedRecolorable: $recolorable
            )
        }
        .onAppear { nameIsFocused = true }
        .task(id: target.id) {
            if target.isNative {
                canEditNativeModel = await session.canEditNativeModel(target)
            } else {
                await session.refreshModelWindows()
            }
        }
    }

    private var canEditNativeBackups: Bool {
        guard target.isNative, canEditNativeModel, let bot = target.bot else { return false }
        return NativeCodexBackupEdit.canEdit(bot)
    }

    private var nativeBackupSection: some View {
        Section("Backup Models") {
            Text("Choose a backup explicitly when sending an individual message.")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach($nativeBackupModels) { $backup in
                let backupID = backup.id
                HStack {
                    TextField("Backup Model ID", text: $backup.model)
                    Button(role: .destructive) {
                        nativeBackupModels.removeAll { $0.id == backupID }
                    } label: {
                        Label("Remove Backup Model", systemImage: "minus.circle")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help("Remove Backup Model")
                }
            }
            if nativeBackupModels.count < MacModelSettings.maximumFallbacks {
                Button("Add Backup Model", systemImage: "plus.circle") {
                    nativeBackupModels.append(BackupModelDraft(model: ""))
                }
            }
        }
    }

    private var nativeBackupModelIDs: [String] {
        nativeBackupModels.map(\.model)
    }

    private var nativeBackupsChanged: Bool {
        target.isNative && nativeBackupModelIDs != (target.bot?.modelSelection.fallbacks ?? []).map(\.model)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The primary selection with the fallbacks under it.
    private var modelSelection: ModelSelection {
        var model = primaryModel
        model.fallbacks = modelFallbacks.isEmpty ? nil : modelFallbacks
        return model
    }

    /// A new fallback starts on the first engine the picker offers.
    private func defaultFallback() -> ModelSelection {
        let listed = session.modelInstances.listed(keeping: [])
        let instance = listed.first ?? session.modelInstances.first
        return ModelSelection(
            instanceId: instance?.instanceId ?? primaryModel.instanceId,
            model: instance?.models.default ?? primaryModel.model
        )
    }

    private var validationMessage: String? {
        if target.bot?.name != name, trimmedName.utf16.count > 100 { return "Name must be 100 characters or fewer." }
        if target.bot?.title != title, title.utf16.count > 200 { return "Title must be 200 characters or fewer." }
        if target.bot?.description != description, description.utf16.count > 4_000 {
            return "Description must be 4,000 characters or fewer."
        }
        if target.isNative {
            guard let bot = target.bot else { return nil }
            let primaryChanged = primaryModel.model != bot.modelSelection.model
            if primaryChanged, MacModelSettings.nativeSelection(primaryModel.model, from: bot.modelSelection) == nil {
                return "Enter a model ID of up to 256 bytes without spaces or a leading dash."
            }
            if nativeBackupsChanged || (canEditNativeBackups && primaryChanged && !nativeBackupModels.isEmpty) {
                return NativeCodexBackupEdit.validationMessage(
                    bot: bot, primaryModel: primaryModel.model, models: nativeBackupModelIDs
                )
            }
            return nil
        }
        if contextBudgetKind == "exchanges" {
            let budgetText = contextBudgetValueText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !budgetText.isEmpty, Int(budgetText).map({ !(0...500).contains($0) }) ?? true {
                return "Kept Exchanges must be a whole number from 0 to 500."
            }
        }
        if target.bot != nil, let problem = MacModelSettings.problem(
            selection: modelSelection,
            roster: session.modelInstances,
            storedFallbacks: target.bot?.modelSelection.fallbacks?.count ?? 0
        ) {
            return problem
        }
        return nil
    }

    private func computerBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { computers.contains(id) },
            set: { enabled in
                if enabled { computers.insert(id) } else { computers.remove(id) }
            }
        )
    }

    private func save() {
        guard !isSaving, !trimmedName.isEmpty, validationMessage == nil else { return }
        failure = nil
        let backupEdit: NativeCodexBackupEdit?
        if nativeBackupsChanged, let bot = target.bot {
            guard canEditNativeBackups, let edit = NativeCodexBackupEdit(
                bot: bot, primaryModel: primaryModel.model, models: nativeBackupModelIDs
            ) else {
                failure = "Open Bot Settings again to edit this bot’s backup models."
                return
            }
            backupEdit = edit
        } else {
            backupEdit = nil
        }
        isSaving = true
        Task { @MainActor in
            defer { isSaving = false }
            do {
                if let bot = target.bot {
                    let model: ModelSelection?
                    if let backupEdit {
                        model = backupEdit.selection
                    } else if target.isNative {
                        model = canEditNativeModel && primaryModel.model != bot.modelSelection.model
                            ? MacModelSettings.nativeSelection(primaryModel.model, from: bot.modelSelection)
                            : nil
                    } else {
                        model = modelSelection
                    }
                    let basePolicy = bot.contextPolicy ?? "hybrid"
                    let baseBudgetKind = bot.contextBudgetKind ?? "off"
                    let baseBudgetVal = bot.contextBudgetValue
                    let parsedBudgetVal = Int(contextBudgetValueText.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { (0...500).contains($0) ? $0 : nil }
                    let cropChanged = avatarCrop != (bot.avatarCrop ?? .mascot)
                    let recolorChanged = !target.isNative && recolorable != (bot.recolorable ?? .none)
                    let baseComputers = Set(bot.computers ?? [])
                    let baseCwd = bot.cwd ?? ""
                    let baseAutoReview = AutoReviewMode(stored: bot.autoReview)
                    let trimmedCwd = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
                    let patch = BotProfilePatch(
                        name: name == bot.name ? nil : trimmedName,
                        title: title == bot.title ? nil : title,
                        description: description == bot.description ? nil : description,
                        notifications: notifications == bot.notifications ? nil : notifications,
                        avatarCrop: cropChanged ? avatarCrop : nil,
                        recolorable: recolorChanged ? recolorable : nil,
                        speakReplies: target.isNative || speakReplies == (bot.speakReplies ?? false) ? nil : speakReplies,
                        modelSelection: backupEdit == nil && model == bot.modelSelection ? nil : model,
                        contextPolicy: target.isNative || contextPolicy == basePolicy ? nil : contextPolicy,
                        contextBudgetKind: target.isNative || contextBudgetKind == baseBudgetKind ? nil : contextBudgetKind,
                        contextBudgetValue: target.isNative || parsedBudgetVal == nil || parsedBudgetVal == baseBudgetVal ? nil : parsedBudgetVal,
                        autoApprove: target.isNative || autoApprove == (bot.autoApprove ?? false) ? nil : autoApprove,
                        autoReview: target.isNative || autoReview == baseAutoReview ? nil : autoReview,
                        approvePeerComms: target.isNative || approvePeerComms == (bot.approvePeerComms ?? false) ? nil : approvePeerComms,
                        bypassPermissions: target.isNative || bypassPermissions == (bot.bypassPermissions ?? false) ? nil : bypassPermissions,
                        computers: target.isNative || computers == baseComputers ? nil : Array(computers).sorted(),
                        cwd: target.isNative || trimmedCwd == baseCwd ? nil : (trimmedCwd.isEmpty ? .clear : .set(trimmedCwd))
                    )
                    if patch.name != nil || patch.title != nil || patch.description != nil
                        || patch.notifications != nil || patch.avatarCrop != nil
                        || patch.recolorable != nil
                        || patch.speakReplies != nil
                        || patch.modelSelection != nil || patch.contextPolicy != nil
                        || patch.contextBudgetKind != nil || patch.contextBudgetValue != nil
                        || patch.autoApprove != nil
                        || patch.autoReview != nil || patch.approvePeerComms != nil
                        || patch.bypassPermissions != nil || patch.computers != nil
                        || patch.cwd != nil {
                        try await session.saveBotSettings(patch, target: target, backupEdit: backupEdit)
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
    let isNative: Bool
    var bot: Bot?
}

struct MacBotDeletionTarget {
    let generation: UUID
    var bot: Bot
}

enum MacBotActionError: LocalizedError {
    case connectionChanged, botUnavailable, roomUnavailable, creationInProgress, skillsUnavailable
    case modelSettingsChanged

    var errorDescription: String? {
        switch self {
        case .connectionChanged: return "The connection changed.\u{00A0} Open the bot controls again."
        case .modelSettingsChanged: return "This bot’s model settings changed.\u{00A0} Open Bot Settings again."
        case .botUnavailable: return "This bot is no longer on the selected fleet."
        case .roomUnavailable: return "This room is no longer on the selected fleet."
        case .creationInProgress: return "A bot is already being created."
        case .skillsUnavailable: return "Imported skills are unavailable on this host."
        }
    }
}
