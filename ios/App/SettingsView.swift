// Settings stays status-first. Network details and destructive pairing
// controls live one level deeper so the everyday screen remains calm.
import SwiftUI
import CompanionCore
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var session: Session
    @State private var enablingNotifications = false
    @State private var confirmSimpleMerge = false
    @State private var refreshingPushHealth = false
    @State private var engines: [Instance] = []
    @State private var loadingEngines = false
    @State private var engineSheet: Instance?
    @State private var profileName = ""
    @State private var profileEmail = ""
    @State private var roomTimeoutText = "5"
    @State private var roomTimeoutError = ""
    @State private var savingRoomTimeout = false
    // Server values the drafts were last seeded from or saved as.  Departure
    // saves only fire after a successful load, and only for fields that
    // differ from these, so placeholders never PATCH over real settings.
    @State private var settingsLoaded = false
    @State private var settingsLoadFailed = false
    @State private var savedProfileName = ""
    @State private var savedProfileEmail = ""
    @State private var savedRoomTimeout = 5
    @FocusState private var focusedProfileField: ProfileField?

    private enum ProfileField: Hashable { case name, email }

    /// DEBUG `-store-preview -preview-voice -open-settings`: the Voice
    /// section comes first, so the screenshot harness can see it without
    /// scrolling (the same rule AgentProfileView uses).
    private static var voiceSectionFirst: Bool {
#if DEBUG
        ProcessInfo.processInfo.arguments.contains("-preview-voice")
#else
        false
#endif
    }
    private let onConnect: (() -> Void)?

    init(onConnect: (() -> Void)? = nil) {
        self.onConnect = onConnect
    }

    var body: some View {
        Form {
            if Self.voiceSectionFirst, session.connection != nil {
                WorkspaceVoiceSection()
            }
            Section("Computer or Server") {
                if let connection = session.connection {
                    NavigationLink {
                        ConnectionSecurityView()
                    } label: {
                        ComputerSettingsRow(
                            name: session.selectedHostName ?? connection.name,
                            status: session.isUsingDirectServerRoute && session.status == .live ? "Connected directly to server" : statusText,
                            connected: session.status == .live,
                            lastReached: session.selectedHostLastReached
                        )
                    }
                } else {
                    Button {
                        onConnect?()
                    } label: {
                        ComputerSettingsRow(
                            name: "Connect a computer or server",
                            status: "Not connected",
                            connected: false
                        )
                    }
                    .disabled(onConnect == nil)
                }
            }

            Section {
                Picker(selection: $session.messagePlaybackSpeed) {
                    ForEach(MessagePlaybackSpeed.allCases, id: \.self) { speed in
                        Text(speed.displayTitle).tag(speed)
                    }
                } label: {
                    Label {
                        Text("Playback Speed")
                    } icon: {
                        SettingsIcon(symbol: "speedometer", color: .blue)
                    }
                }
            } header: {
                Text("Message Audio")
            } footer: {
                Text("Applies to voice clips and saved recordings on this device.")
            }

            if session.supportsMacHostControls {
                MacUpdateSection()
            }

            Section {
                if notificationsAreEnabled {
                    notificationRow
                        .accessibilityHint(notificationAccessibilityHint)
                } else {
                    Button {
                        enablingNotifications = true
                        Task {
                            await session.enableNotifications()
                            enablingNotifications = false
                        }
                    } label: {
                        notificationRow
                    }
                    .disabled(enablingNotifications)
                    .accessibilityHint(notificationAccessibilityHint)
                }
            } footer: {
                Text("Alerts reach this iPhone while BotFleet is open or in the background.\u{00A0} Closed-app delivery needs push set up on your computer, and the section below says whether it is working.")
            }

            if session.connection != nil {
                Section {
                    pushHealthRow
                } header: {
                    Text("Closed-app notifications")
                } footer: {
                    Text(pushHealthFooter)
                }
            }

            // The reading size is a device choice, not a workspace one:  it
            // has to work with no computer paired, so it sits outside the
            // connected section and never talks to the server.
            Section {
                ChatTextSizeSetting()
            } header: {
                Text("Appearance")
            } footer: {
                Text("The size of chat text on this iPhone.\u{00A0} It stays on this device.")
            }

            if session.connection != nil {
                Section {
                    NavigationLink {
                        TasksRoutinesView()
                    } label: {
                        Label {
                            Text("Tasks & Routines")
                        } icon: {
                            SettingsIcon(symbol: "calendar.badge.clock", color: .orange)
                        }
                    }

                    NavigationLink {
                        ConnectedAppsView()
                    } label: {
                        Label {
                            Text("Connected Apps")
                        } icon: {
                            SettingsIcon(symbol: "link", color: .blue)
                        }
                    }

                    if session.supportsMacHostControls {
                        NavigationLink {
                            LocalVmView(vmHostGeneration: session.vmHostGeneration)
                                .id(session.vmHostGeneration)
                        } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Virtual Machines & Mac SSH")
                                    Text(session.vmControllerLabel)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            } icon: {
                                SettingsIcon(symbol: "desktopcomputer", color: .teal)
                            }
                        }
                    }

                    NavigationLink {
                        FleetModelsView()
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Models")
                                Text("Every bot's primary and fallbacks")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            SettingsIcon(symbol: "cpu", color: .green)
                        }
                    }

                    NavigationLink {
                        UsageView()
                    } label: {
                        Label {
                            Text("Usage & Cost")
                        } icon: {
                            SettingsIcon(symbol: "chart.bar.xaxis", color: .green)
                        }
                    }

                    NavigationLink {
                        SharedMemoryView()
                    } label: {
                        HStack {
                            Label {
                                Text("Shared Memory")
                            } icon: {
                                SettingsIcon(symbol: "memorychip", color: .pink)
                            }
                            Spacer()
                            SharedMemoryStateText()
                        }
                    }

                    Picker(selection: Binding(
                        get: { session.config?.isProjectsMode == true ? "projects" : "simple" },
                        set: { mode in
                            if mode == "simple", session.config?.isProjectsMode == true {
                                confirmSimpleMerge = true
                            } else {
                                Task { _ = await session.updateConversationMode(mode) }
                            }
                        }
                    )) {
                        Text("Simple").tag("simple")
                        Text("Projects").tag("projects")
                    } label: {
                        Label {
                            Text("Workspace Arrangement")
                        } icon: {
                            SettingsIcon(symbol: "square.grid.2x2", color: .teal)
                        }
                    }
                    .disabled(!settingsLoaded)

                    Picker(selection: Binding(
                        get: {
                            BusySendPolicy.resolveMode(configured: session.config?.busySendDefault).rawValue
                        },
                        set: { mode in
                            Task { _ = await session.updateBusySendDefault(mode) }
                        }
                    )) {
                        Text("Steer").tag("steer")
                        Text("Queue").tag("queue")
                    } label: {
                        Label {
                            Text("Busy Sends")
                        } icon: {
                            SettingsIcon(symbol: "arrow.triangle.branch", color: .orange)
                        }
                    }
                    .disabled(!settingsLoaded)

                    Picker(selection: Binding(
                        get: { BotListSortMode(configValue: session.config?.botListSortMode) },
                        set: { mode in
                            Task { _ = await session.updateBotListSortMode(mode) }
                        }
                    )) {
                        ForEach(BotListSortMode.allCases, id: \.rawValue) { mode in
                            Text(mode.displayTitle).tag(mode)
                        }
                    } label: {
                        Label {
                            Text("Bot List Order")
                        } icon: {
                            SettingsIcon(symbol: "arrow.up.arrow.down", color: .blue)
                        }
                    }
                    .disabled(!settingsLoaded)

                    Picker(selection: Binding(
                        get: { session.config?.terminology ?? "channels" },
                        set: { newTerm in
                            Task {
                                if newTerm == "custom" {
                                    // Keep whatever is already stored so
                                    // switching back does not blank the word.
                                    _ = await session.updateTerminology(
                                        "custom",
                                        custom: session.config?.roomLabels
                                    )
                                } else {
                                    _ = await session.updateTerminology(newTerm)
                                }
                            }
                        }
                    )) {
                        Text("Channels").tag("channels")
                        Text("Groups").tag("groups")
                        Text("Projects").tag("projects")
                        Text("Apps").tag("apps")
                        Text("Topics").tag("topics")
                        Text("Repos").tag("repos")
                        Text("Custom").tag("custom")
                    } label: {
                        Label {
                            Text("Room Terminology")
                        } icon: {
                            SettingsIcon(symbol: "text.bubble", color: .indigo)
                        }
                    }
                    .disabled(!settingsLoaded)
                    if session.config?.terminology == "custom" {
                        CustomRoomTermFields(session: session, editable: settingsLoaded)
                    }

                    Toggle(isOn: showToolCallsBinding) {
                        Label {
                            Text("Show Tool Calls")
                        } icon: {
                            SettingsIcon(symbol: "wrench.and.screwdriver", color: .purple)
                        }
                    }
                    .disabled(!settingsLoaded)

                    Toggle(isOn: summarizeToolCallsBinding) {
                        Label {
                            Text("Summarize Bot Tasks")
                        } icon: {
                            SettingsIcon(symbol: "rectangle.stack", color: .mint)
                        }
                    }
                    .disabled(!settingsLoaded)
                } header: {
                    Text("Workspace")
                } footer: {
                    Text(workspaceFooter)
                }

                if !Self.voiceSectionFirst {
                    WorkspaceVoiceSection()
                }

                Section {
                    HStack {
                        Label {
                            Text("\(roomTerm) Turn Timeout")
                        } icon: {
                            SettingsIcon(symbol: "timer", color: .orange)
                        }
                        Spacer()
                        TextField("5", text: $roomTimeoutText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: 72)
                            .disabled(savingRoomTimeout || !settingsLoaded)
                            .onSubmit { Task { await saveRoomTimeout() } }
                        Text("min")
                            .foregroundStyle(.secondary)
                        Button("Save") {
                            Task { await saveRoomTimeout() }
                        }
                        .disabled(savingRoomTimeout || !settingsLoaded)
                    }
                    if !roomTimeoutError.isEmpty {
                        Text(roomTimeoutError)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text(roomTermPlural)
                } footer: {
                    Text("How long a \(roomTerm.lowercased()) turn can run before it stops.")
                }

                Section {
                    TextField("Name", text: $profileName)
                        .textContentType(.name)
                        .autocorrectionDisabled()
                        .focused($focusedProfileField, equals: .name)
                        .disabled(!settingsLoaded)
                        .onSubmit { focusedProfileField = nil }
                    TextField("Email", text: $profileEmail)
                        .textContentType(.emailAddress)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedProfileField, equals: .email)
                        .disabled(!settingsLoaded)
                        .onSubmit { focusedProfileField = nil }
                    if settingsLoadFailed && !settingsLoaded {
                        HStack {
                            Text("Could not load settings.")
                                .font(.footnote)
                                .foregroundStyle(.red)
                            Spacer()
                            Button("Retry") {
                                Task { await loadSettingsExtras() }
                            }
                            .font(.footnote)
                        }
                    }
                } header: {
                    Text("You")
                } footer: {
                    Text(
                        settingsLoaded
                            ? "Shown in the sidebar.\u{00A0} Saved when you leave a field."
                            : "Settings load from your computer before you can edit workspace, name, email, or the channel turn timeout."
                    )
                }

                Section {
                    if loadingEngines && engines.isEmpty {
                        HStack {
                            ProgressView()
                                .controlSize(.small)
                            Text("Loading engines…")
                                .foregroundStyle(.secondary)
                        }
                    } else if engines.isEmpty {
                        Text("No engines yet.\u{00A0} Finish setup in the Mac app.")
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(engines) { engine in
                                    Button {
                                        engineSheet = engine
                                    } label: {
                                        EngineChip(instance: engine)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                } header: {
                    Text("Engines")
                } footer: {
                    Text("Tap an engine to finish setup on Mac.")
                }
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await session.refreshNotificationAuthorization()
            // Refresh push-health once on appear.  The row stays useful on
            // subsequent re-entries because `Session.pushSenderHealth` is
            // cached; we deliberately do not poll it (it would re-fire on
            // every background/foreground and the sidecar updates only on
            // an actual send anyway).
            if session.connection != nil {
                // Enter engine loading before push-health / config preflight
                // so an empty cache does not flash "No engines yet" for up
                // to ~20s per request.
                loadingEngines = true
                await session.refreshPushSenderHealth()
                await loadSettingsExtras()
            }
        }
        .onChange(of: session.connection?.id) { _, _ in
            Task { await loadSettingsExtras() }
        }
        .onChange(of: session.cachedInstances) { _, roster in
            // A background probe settled and the harness pushed the new roster:
            // an engine shown as "Checking" now says what it found.
            guard session.connection != nil, !roster.isEmpty else { return }
            engines = settingsEngines(from: roster)
        }
        .onChange(of: focusedProfileField) { previous, next in
            // Save when a profile field loses focus (return key, tapping
            // elsewhere, keyboard dismissal, or moving to the other field)
            // so the edit is not held until the view disappears.
            guard previous != nil, previous != next, profileIsDirty else { return }
            Task { await saveProfile() }
        }
        .onChange(of: session.config?.profile?.name) { _, name in
            let server = name ?? ""
            let previous = savedProfileName
            savedProfileName = server
            profileName = SettingsDraftPreservation.text(
                draft: profileName,
                previousSaved: previous,
                server: server
            )
        }
        .onChange(of: session.config?.profile?.email) { _, email in
            let server = email ?? ""
            let previous = savedProfileEmail
            savedProfileEmail = server
            profileEmail = SettingsDraftPreservation.text(
                draft: profileEmail,
                previousSaved: previous,
                server: server
            )
        }
        .onChange(of: session.config?.rooms?.turnTimeoutMinutes) { _, minutes in
            guard let minutes else { return }
            let previous = savedRoomTimeout
            savedRoomTimeout = minutes
            guard !savingRoomTimeout else { return }
            roomTimeoutText = SettingsDraftPreservation.timeoutMinutes(
                draft: roomTimeoutText,
                previousSaved: previous,
                server: minutes
            )
        }
        .sheet(item: $engineSheet) { engine in
            EngineSetupSheet(instance: engine)
        }
        .onDisappear {
            // Only persist drafts the user actually changed after the real
            // values loaded.  Leaving before `loadSettingsExtras()` finishes
            // must not PATCH the "" / "" / "5" placeholders.
            guard settingsLoaded else { return }
            let profileDirty = profileIsDirty
            let timeoutDirty = roomTimeoutIsDirty
            guard profileDirty || timeoutDirty else { return }
            Task {
                if profileDirty { await saveProfile() }
                if timeoutDirty { await saveRoomTimeout() }
            }
        }
        .refreshable {
            // Pull-to-refresh on the whole form: the row itself is the
            // obvious target, but a system refresh on the parent makes
            // the gesture discoverable without crowding the row.
            await session.refreshPushSenderHealth()
        }
        .confirmationDialog(
            "Merge Extra Threads?",
            isPresented: $confirmSimpleMerge,
            titleVisibility: .visible
        ) {
            Button("Merge All Threads") {
                Task { _ = await session.updateConversationMode("simple", mergeThreads: true) }
            }
            Button("Keep Extra Threads Hidden") {
                Task { _ = await session.updateConversationMode("simple") }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Simple is one conversation per bot.\u{00A0} Merge extra threads into that conversation, or keep them saved but hidden.\u{00A0} If some belong to different Apps or folders, nothing is merged and this arrangement stays.")
        }
    }

    private var showToolCallsBinding: Binding<Bool> {
        Binding(
            get: { session.config?.features?.showsToolCalls ?? true },
            set: { next in
                Task { _ = await session.updateFeatures(showToolCalls: next) }
            }
        )
    }

    private var summarizeToolCallsBinding: Binding<Bool> {
        Binding(
            get: { session.config?.features?.summarizesToolCalls ?? true },
            set: { next in
                Task { _ = await session.updateFeatures(summarizeToolCalls: next) }
            }
        )
    }

    private func loadSettingsExtras() async {
        // Do not flip settingsLoaded false on every reload — that would re-open
        // the placeholder-save hole while a refresh is in flight.  First open
        // already starts with false; only set true after a successful seed.
        guard session.connection != nil else {
            engines = []
            loadingEngines = false
            // Leave drafts alone so typing during disconnect is not wiped.
            return
        }
        // Mark loading before configStatus (and any caller-side preflight) so
        // an empty engines cache is not shown as "No engines yet".
        loadingEngines = true
        if let status = await session.configStatus() {
            let serverName = status.profile?.name ?? ""
            let serverEmail = status.profile?.email ?? ""
            let serverTimeout = status.rooms?.turnTimeoutMinutes ?? 5

            let previousName = savedProfileName
            let previousEmail = savedProfileEmail
            let previousTimeout = savedRoomTimeout

            // Always refresh baselines from the server for dirty detection.
            savedProfileName = serverName
            savedProfileEmail = serverEmail
            savedRoomTimeout = serverTimeout

            // Only replace drafts that still match the previous baseline.
            profileName = SettingsDraftPreservation.text(
                draft: profileName,
                previousSaved: previousName,
                server: serverName
            )
            profileEmail = SettingsDraftPreservation.text(
                draft: profileEmail,
                previousSaved: previousEmail,
                server: serverEmail
            )
            roomTimeoutText = SettingsDraftPreservation.timeoutMinutes(
                draft: roomTimeoutText,
                previousSaved: previousTimeout,
                server: serverTimeout
            )
            settingsLoaded = true
            settingsLoadFailed = false
        } else if !settingsLoaded {
            settingsLoadFailed = true
        }
        engines = settingsEngines(from: await session.instances())
        loadingEngines = false
    }

    /// The engines Settings lists.
    private func settingsEngines(from fetched: [Instance]) -> [Instance] {
        fetched.filter { inst in
            // DeepSeek is Harness only: filter out standalone/legacy direct deepseek driver
            if inst.driverKind == "deepseek" || inst.driverKind == "deepseekAgent" || inst.id == "deepseek" {
                return false
            }
            // An optional integration nobody has set up stays out of the list, as on the Mac.
            return inst.isEnabled && inst.isListed()
        }
    }

    private var roomTerm: String { session.config?.roomTerminologyLabel ?? "Channel" }
    private var roomTermPlural: String { session.config?.roomTerminologyPlural ?? "Channels" }
    private var roomTermLowered: String { session.config?.roomTerminologyLabelLowered ?? "channel" }

    private var normalizedProfileName: String {
        profileName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var normalizedProfileEmail: String {
        profileEmail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var profileIsDirty: Bool {
        normalizedProfileName != savedProfileName
            || normalizedProfileEmail != savedProfileEmail.lowercased()
    }

    private var roomTimeoutIsDirty: Bool {
        let trimmed = roomTimeoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        return Int(trimmed) != savedRoomTimeout
    }

    private func saveProfile() async {
        // Never write drafts that were not seeded from the server.
        guard settingsLoaded else { return }
        let name = normalizedProfileName
        let email = normalizedProfileEmail
        let nameChanged = name != savedProfileName
        let emailChanged = email != savedProfileEmail.lowercased()
        guard nameChanged || emailChanged else { return }
        // PATCH only dirty fields so a concurrent Mac edit of the sibling
        // is not overwritten with a stale value from initial load.
        if await session.updateProfile(
            name: nameChanged ? name : nil,
            email: emailChanged ? email : nil
        ) != nil {
            if nameChanged { savedProfileName = name }
            if emailChanged { savedProfileEmail = email }
        }
    }

    private func saveRoomTimeout() async {
        guard settingsLoaded else { return }
        let trimmed = roomTimeoutText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let minutes = Int(trimmed), minutes >= 1, minutes <= 1_440 else {
            roomTimeoutError = "Enter a whole number from 1 to 1,440."
            return
        }
        roomTimeoutError = ""
        savingRoomTimeout = true
        if await session.updateRoomTurnTimeout(minutes: minutes) == nil {
            roomTimeoutError = "Could not save the \(roomTerm.lowercased()) turn limit."
        } else {
            roomTimeoutText = String(minutes)
            savedRoomTimeout = minutes
        }
        savingRoomTimeout = false
    }

    private var workspaceFooter: String {
        guard settingsLoaded else {
            return "Workspace arrangement, terminology, and tool toggles unlock after settings load from your computer."
        }
        return session.config?.isProjectsMode == true
            ? "Any number of threads under each bot and \(roomTermLowered).\u{00A0} A thread can be tied to one \(roomTermLowered) on your computer."
            : "Simple is one conversation per bot.\u{00A0} That word is a group thread invited bots and you can all write in."
    }

    private var notificationsAreEnabled: Bool {
        switch session.notificationAuthorization {
        case .authorized, .provisional, .ephemeral: return true
        default: return false
        }
    }

    private var notificationAccessibilityHint: String {
        if notificationsAreEnabled { return "Notifications are enabled" }
        if session.notificationAuthorization == .denied { return "Opens iPhone Settings" }
        return "Asks for permission to send notifications"
    }

    private var notificationRow: some View {
        HStack(spacing: 12) {
            SettingsIcon(symbol: "bell.fill", color: .red)
            Text("Notifications")
                .foregroundStyle(.primary)
            Spacer()
            if enablingNotifications {
                ProgressView()
                    .controlSize(.small)
            } else {
                Text(session.notificationStatusText)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// The push-sender health row.  Copy follows #389: a single line that
    /// tells the owner what the sidecar reported, optionally with a
    /// detail line under it.  Loading and "not reported" are visibly
    /// different from "configured" so a missing key is not silently
    /// rendered as healthy.
    private var pushHealthRow: some View {
        HStack(alignment: .top, spacing: 12) {
            SettingsIcon(symbol: "antenna.radiowaves.left.and.right", color: .green)
            VStack(alignment: .leading, spacing: 4) {
                Text(pushHealthPrimary)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                if let detail = pushHealthDetail {
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if refreshingPushHealth {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Refreshes when pulled")
        .task(id: session.connection?.id) {
            // Re-fetch when the user pairs a new computer: the row's value
            // belongs to the active pairing, not whatever was cached at
            // launch.
            await session.refreshPushSenderHealth()
        }
    }

    /// One-line summary that fits in the row.  The detail line carries
    /// the dropped/failed counts when there is anything worth surfacing.
    private var pushHealthPrimary: String {
        if session.pushSenderHealthNotReported {
            return PushSenderHealthView.notReported
        }
        if let health = session.pushSenderHealth {
            return PushSenderHealthView.summary(health)
        }
        return "Checking closed-app delivery…"
    }

    private var pushHealthDetail: String? {
        guard let health = session.pushSenderHealth else { return nil }
        return PushSenderHealthView.detail(health)
    }

    /// Short footer that explains the row without repeating the summary.
    /// "Not reported" deserves its own copy because it points the user at
    /// a software update rather than at a setting on their computer.
    private var pushHealthFooter: String {
        if session.pushSenderHealthNotReported {
            return "This computer's BotFleet is older than the version that reports this row.\u{00A0} Update BotFleet on your computer to see it."
        }
        return "Pull down to refresh.\u{00A0} The status reflects what your computer last reported."
    }

    private var statusText: String {
        session.status.settingsText(directServer: session.isUsingDirectServerRoute)
    }
}

private struct ComputerSettingsRow: View {
    let name: String
    let status: String
    let connected: Bool
    var lastReached: Date? = nil

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(BotPalette.color("blue").opacity(0.14))
                    .frame(width: 38, height: 38)
                Image(systemName: "laptopcomputer")
                    .foregroundStyle(BotPalette.color("blue"))
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    Circle()
                        .fill(connected ? Color.green : Color.secondary)
                        .frame(width: 7, height: 7)
                    Text(status)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let lastReached {
                    Text("Last Reached \(lastReached, format: .dateTime.month(.abbreviated).day().year().hour().minute())")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

private struct HostContactRow: View {
    let lastReached: Date?
    var title: LocalizedStringKey = "Last Reached"

    var body: some View {
        LabeledContent(title) {
            if let lastReached {
                Text(lastReached, format: .dateTime.month(.abbreviated).day().year().hour().minute())
            } else {
                Text("No Contact Time Recorded")
            }
        }
    }
}

/// Shared with WorkspaceVoiceSettings.swift, so the Voice rows match.
struct SettingsIcon: View {
    let symbol: String
    let color: Color

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 28, height: 28)
            .background(color, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct ConnectionSecurityView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingSignOut = false
    @State private var editingAddress = false
    @State private var addressText = ""
    @State private var showingFullAddress = false
    @State private var copiedAddress = false
    @State private var refreshing = false
    @State private var confirmingServerRemoval = false
    @State private var showingDirectServerPairing = false

    var body: some View {
        Form {
            if let connection = session.connection {
                Section {
                    HStack(spacing: 14) {
                        let hostName = session.selectedHostName ?? connection.name
                        ProfileAvatar(name: hostName, size: 46)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(hostName)
                                .font(.headline)
                            Label(session.status.settingsText(directServer: session.isUsingDirectServerRoute),
                                  systemImage: session.status == .live ? "checkmark.circle.fill" : "circle.dotted")
                                .font(.subheadline)
                                .foregroundStyle(session.status == .live ? Color.green : Color.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .combine)
                    HostContactRow(lastReached: session.selectedHostLastReached)
                }

                Section {
                    DisclosureGroup(connection.isServerPairing ? "Server Address" : "Mac Address") {
                        VStack(alignment: .leading, spacing: 12) {
                            Group {
                                if showingFullAddress {
                                    Text(connection.displayAddress)
                                        .textSelection(.enabled)
                                } else {
                                    Text(shortened(connection.displayAddress))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)

                            HStack(spacing: 16) {
                                Button(showingFullAddress ? "Hide full address" : "Show full address") {
                                    showingFullAddress.toggle()
                                }
                                Button(copiedAddress ? "Copied" : "Copy") {
                                    UIPasteboard.general.string = connection.displayAddress
                                    copiedAddress = true
                                    Task {
                                        try? await Task.sleep(for: .seconds(2))
                                        copiedAddress = false
                                    }
                                }
                            }
                            .font(.subheadline.weight(.medium))
                        }
                        .padding(.top, 10)
                    }

                    if !connection.isServerPairing, session.isUsingDirectServerRoute {
                        HostContactRow(lastReached: session.lastReached(connection), title: "Mac Last Reached")
                    }

                    Button("Edit address") {
                        addressText = connection.displayAddress
                        editingAddress = true
                    }
                }

                Section("Direct Server Connection") {
                    if connection.isServerPairing {
                        Label("Primary Server Pairing", systemImage: "server.rack")
                    } else if let server = connection.bridgeConnection {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(server.name)
                                    .font(.headline)
                                if session.isUsingDirectServerRoute && session.status == .live {
                                    Text("Active")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.green)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.green.opacity(0.14), in: Capsule())
                                }
                            }
                            Text(server.displayAddress)
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                            Text(
                                connection.prefersBridge
                                    ? "This iPhone connects directly to \(server.name) and falls back to \(connection.name) if the server does not answer."
                                    : "Paired, waiting for server-first mode. Turn on Connect Directly to Server below to reach the server even when your Mac is asleep."
                            )
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        if !session.isUsingDirectServerRoute {
                            HostContactRow(lastReached: session.lastReached(server))
                        }
                        Toggle(
                            "Connect Directly to Server",
                            isOn: Binding(
                                get: { connection.preferDirectServer == true },
                                set: { session.setPreferDirectServer($0) }
                            )
                        )
                        Button("Replace server pairing") {
                            showingDirectServerPairing = true
                        }
                        Button("Remove server pairing from this iPhone", role: .destructive) {
                            confirmingServerRemoval = true
                        }
                    } else {
                        Text("Pair directly with your BotFleet server so this iPhone works independently without going through your Mac.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Button {
                            showingDirectServerPairing = true
                        } label: {
                            Label("Connect Server Directly", systemImage: "server.rack")
                        }
                    }
                }

                if session.macApprovalLinkScope != nil {
                    macApprovalLinkSection
                        .task(id: session.macApprovalLinkScope) { await session.refreshMacApprovalLink() }
                }

                Section("Troubleshooting") {
                    Text(troubleshootingText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)

                    Button {
                        refreshing = true
                        Task {
                            await session.refresh()
                            refreshing = false
                        }
                    } label: {
                        HStack {
                            Text("Try reconnecting")
                            if refreshing {
                                Spacer()
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(refreshing)
                }

                Section {
                    Button("Remove connection from this iPhone", role: .destructive) {
                        confirmingSignOut = true
                    }
                }
            } else {
                ContentUnavailableView("No computer connected", systemImage: "laptopcomputer.slash")
            }
        }
        .navigationTitle("Connection & Security")
        .navigationBarTitleDisplayMode(.inline)
        .alert("Edit address", isPresented: $editingAddress) {
            TextField(session.connection?.isServerPairing == true ? "Server address" : "Computer address", text: $addressText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Save") {
                if !session.updateAddress(addressText) {
                    session.actionError = "Enter a valid BotFleet pairing address."
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(session.connection?.isServerPairing == true
                 ? "Use your BotFleet server’s phone pairing address."
                 : "Use the address shown in Phone settings on your computer.")
        }
        .confirmationDialog(
            "Remove this connection?",
            isPresented: $confirmingSignOut,
            titleVisibility: .visible
        ) {
            Button("Remove from this iPhone", role: .destructive) {
                session.signOut()
                dismiss()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if session.macApprovalLinkScope != nil && session.macApprovalLinkStatus != .disabled {
                Text("Removing these connections only affects this iPhone.\u{00A0} Turn off Mac Approval Relay first to stop relayed notifications.")
            } else {
                Text(session.connection?.isServerPairing == true
                     ? "This removes the connection from this iPhone.\u{00A0} The server keeps this iPhone listed until you remove it there."
                     : "This removes the connection from this iPhone.\u{00A0} To revoke access on your Mac, open BotFleet → Settings → Phone and remove this device.")
            }
        }
        .confirmationDialog(
            "Remove the server pairing?",
            isPresented: $confirmingServerRemoval,
            titleVisibility: .visible
        ) {
            Button("Remove from this iPhone", role: .destructive) {
                session.forgetServerPairing()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(session.macApprovalLinkScope != nil && session.macApprovalLinkStatus != .disabled
                 ? "Your Mac stays paired.\u{00A0} Turn off Mac Approval Relay first to stop relayed notifications.\u{00A0} The server keeps this phone listed until you remove it there."
                 : "This removes the server from this iPhone only, and your Mac pairing stays.\u{00A0} The server keeps this phone listed until you remove it there.")
        }
        .sheet(isPresented: $showingDirectServerPairing) {
            PairingView(
                mode: .attachServer,
                onCancel: { showingDirectServerPairing = false },
                onComplete: { showingDirectServerPairing = false }
            )
            .environmentObject(session)
        }
    }

    private var macApprovalLinkSection: some View {
        Section {
            if session.macApprovalLinkBusy {
                ProgressView("Waiting for both computers")
            } else {
                LabeledContent("Status", value: macApprovalLinkStatusText)
                if session.macApprovalLinkStatus != .enabled, session.canEnableMacApprovalLink {
                    Button(session.macApprovalLinkStatus == .incomplete ? "Retry Setup" : "Turn On") {
                        Task { await session.setMacApprovalLink(enabled: true) }
                    }
                }
                if session.macApprovalLinkStatus != .disabled {
                    Button("Turn Off", role: .destructive) {
                        Task { await session.setMacApprovalLink(enabled: false) }
                    }
                }
                if session.macApprovalLinkStatus == .incomplete || session.macApprovalLinkStatus == .unavailable {
                    Button("Check Again") { Task { await session.refreshMacApprovalLink() } }
                }
                if let error = session.macApprovalLinkError {
                    Text(error).font(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Mac Approval Relay")
        } footer: {
            Text(session.canEnableMacApprovalLink
                 ? "Use your paired server to deliver this Mac’s approvals to this iPhone while BotFleet is closed."
                 : "Setup requires a saved HTTPS address for the paired server.")
        }
    }

    private var macApprovalLinkStatusText: String {
        switch session.macApprovalLinkStatus {
        case .unavailable: return "Couldn’t Check Either Host"
        case .incomplete: return "Setup Incomplete"
        case .unchecked: return "Not Yet Checked"
        case .disabled: return "Off"
        case .enabled: return "On"
        }
    }

    private var troubleshootingText: String {
        switch session.status {
        case .live:
            return session.isUsingDirectServerRoute
                ? "Connected directly to the BotFleet server and responding normally."
                : "This computer is connected and responding normally."
        case .connecting:
            return "BotFleet is trying the saved connection automatically."
        case let .offline(reason):
            return reason
        case .macOffline:
            return session.isUsingDirectServerRoute
                ? "The BotFleet server is not answering right now.\u{00A0} Check that the server is reachable, then retry."
                : "Your Mac is not running BotFleet.\u{00A0} Open the app on your computer, or connect directly to a server above, then retry."
        case .unauthorized:
            return "This phone was removed from the computer or server. Pair it again to reconnect."
        case .unpaired:
            return "This phone is not paired with a computer or server."
        }
    }

    private func shortened(_ address: String) -> String {
        guard address.count > 14 else { return address }
        let leadingCount = min(20, max(8, address.count - 8))
        return "\(address.prefix(leadingCount))…\(address.suffix(6))"
    }
}

private extension Session.Status {
    func settingsText(directServer: Bool) -> String {
        switch self {
        case .live: return directServer ? "Connected directly to server" : "Connected"
        case .connecting: return "Connecting…"
        case .unpaired: return "Not paired"
        case .unauthorized: return "Needs pairing"
        case .offline: return "Offline"
        case .macOffline: return directServer ? "Server offline" : "Mac offline"
        }
    }
}

/// The custom room word, in both forms.
///
/// Two fields rather than one because English plurals are not reliably an
/// added "s".  The plural follows the singular until it is edited by hand,
/// so the ordinary case is still one word to type.
struct CustomRoomTermFields: View {
    @ObservedObject var session: Session
    var editable: Bool = true
    @State private var singular = ""
    @State private var plural = ""
    @State private var pluralEdited = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Enter both forms.\u{00A0} The plural is not always just an added \"s\", so it has its own box — Category and Categories.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                TextField("App", text: $singular)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .disabled(!editable)
                    .onChange(of: singular) { _, next in
                        if !pluralEdited { plural = Self.suggestPlural(next) }
                    }
                    .onSubmit(save)
                TextField("Apps", text: $plural)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .disabled(!editable)
                    .onChange(of: plural) { _, _ in pluralEdited = true }
                    .onSubmit(save)
            }
            Button("Save", action: save)
                .disabled(!editable || singular.trimmingCharacters(in: .whitespaces).isEmpty)
        }
        .onAppear {
            singular = session.config?.roomLabels?.singular ?? ""
            plural = session.config?.roomLabels?.plural ?? ""
            pluralEdited = !plural.isEmpty
        }
    }

    private func save() {
        guard editable else { return }
        let one = singular.trimmingCharacters(in: .whitespaces)
        guard !one.isEmpty else { return }
        let many = plural.trimmingCharacters(in: .whitespaces)
        let labels = RoomLabels(singular: one, plural: many.isEmpty ? Self.suggestPlural(one) : many)
        Task { _ = await session.updateTerminology("custom", custom: labels) }
    }

    /// Mirrors `suggestPlural` in shared/terminology.ts.  It is a pre-fill,
    /// never a rule: whatever is left in the field is what gets stored.
    static func suggestPlural(_ singular: String) -> String {
        let word = singular.trimmingCharacters(in: .whitespaces)
        guard !word.isEmpty else { return "" }
        let lower = word.lowercased()
        let letters = word.filter(\.isLetter)
        let shouting = letters.count > 1 && letters == letters.uppercased()
        func suffix(_ value: String) -> String { shouting ? value.uppercased() : value }
        if lower.hasSuffix("s") || lower.hasSuffix("x") || lower.hasSuffix("z")
            || lower.hasSuffix("ch") || lower.hasSuffix("sh") {
            return word + suffix("es")
        }
        if lower.hasSuffix("y"), let before = lower.dropLast().last, !"aeiou".contains(before) {
            return word.dropLast() + suffix("ies")
        }
        if lower.hasSuffix("fe") { return word.dropLast(2) + suffix("ves") }
        if lower.hasSuffix("f"), !lower.hasSuffix("ff") { return word.dropLast() + suffix("ves") }
        return word + suffix("s")
    }
}

private struct EngineChip: View {
    let instance: Instance

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(instance.settingsDisplayName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Text(instance.snapshot.engineStatusLabel)
                .font(.caption)
                .foregroundStyle(statusColor)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    private var statusColor: Color {
        switch instance.snapshot.engineStatusLabel {
        case "Ready": return .green
        case "Sign in": return .orange
        default: return .secondary
        }
    }
}

private struct EngineSetupSheet: View {
    let instance: Instance
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text(instance.settingsDisplayName)
                    .font(.title2.weight(.semibold))
                Text(instance.snapshot.engineStatusLabel)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if let detail = instance.snapshot.engineProblemDetail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Text("Finish setup in the Mac app.")
                    .font(.body)
                    .foregroundStyle(.primary)
                Spacer()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
            .navigationTitle("Engine")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}
