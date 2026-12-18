import SwiftUI
import CompanionCore

struct MacModelsSettingsView: View {
    @ObservedObject var session: MacSession

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("Configured Model Engines") {
                    VStack(alignment: .leading, spacing: 10) {
                        if session.modelInstances.isEmpty {
                            Text("No model engines loaded yet.")
                                .font(.callout)
                                .foregroundColor(.secondary)
                        } else {
                            ForEach(session.modelInstances) { instance in
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(instance.settingsDisplayName)
                                            .font(.subheadline.weight(.medium))
                                        Text("\(instance.models.options.count) model(s) · Default: \(instance.models.default)")
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                    Spacer()
                                    Text(instance.driverKind)
                                        .font(.caption.monospaced())
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let client = session.harnessClient {
                    HostedPlanUsage(client: client, host: session.routineHostLabel)
                        .id(session.archiveRoute)
                }

                GroupBox("Local Cost Ledger") {
                    VStack(alignment: .leading, spacing: 8) {
                        if let totals = session.costTotals {
                            Text(String(format: "Total Recorded Spend: $%.4f (%d entries)", totals.totalCostUSD, totals.entryCount))
                                .font(.subheadline.weight(.medium))
                            Text("Tokens: \(totals.inputTokens) in · \(totals.outputTokens) out · \(totals.cachedInputTokens) cached")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            Text("Cost ledger totals will appear after native turns run.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Button("Refresh Cost Ledger") {
                            Task { await session.refreshCostTotals() }
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .task {
            await session.refreshCostTotals()
        }
    }
}

/// Keep server allowances separate from the local cost ledger.  Fetch on
/// demand so opening another Settings tab cannot trigger a provider read.
private struct HostedPlanUsage: View {
    let client: CompanionClient
    let host: String
    @State private var request: UUID?
    @State private var groups: [QuotaWindowGroup] = []
    @State private var notice: String?
    @State private var checked: Date?
    @State private var failed = false

    var body: some View {
        GroupBox("Plan Usage") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(verbatim: host).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if request != nil {
                        ProgressView().controlSize(.small).accessibilityLabel("Loading Plan Usage")
                    }
                    Button(checked == nil && !failed && request == nil ? "Show Plan Usage" : "Refresh") {
                        failed = false
                        request = UUID()
                    }
                    .disabled(request != nil)
                }
                if failed {
                    Text("Couldn’t load plan usage from this host.").foregroundStyle(.secondary)
                }
                if let checked {
                    Text("Last checked \(checked.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let notice {
                        Text(notice).font(.callout).foregroundStyle(.secondary)
                    } else if groups.isEmpty {
                        Text("No plan allowances reported yet.").foregroundStyle(.secondary)
                    }
                    TimelineView(.periodic(from: checked, by: 60)) { context in
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(groups) { group in
                                Divider()
                                Text(verbatim: group.title).font(.subheadline.weight(.semibold))
                                ForEach(group.windows.indices, id: \.self) { index in
                                    PlanAllowanceRow(
                                        window: group.windows[index],
                                        nowMs: context.date.timeIntervalSince1970 * 1000
                                    )
                                }
                            }
                        }
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task(id: request) {
            guard let attempt = request else { return }
            defer { if request == attempt { request = nil } }
            do {
                let snapshot = try await client.quotas()
                guard !Task.isCancelled, request == attempt else { return }
                let reported = QuotaDisplay.groupedWindows(snapshot.windows)
                groups = reported
                notice = QuotaDisplay.localQuotaNotice(
                    snapshot.localQuota, botFleetWindowCount: reported.reduce(0) { $0 + $1.windows.count }
                )
                checked = Date()
                failed = false
            } catch {
                guard !Task.isCancelled, request == attempt else { return }
                failed = true
            }
        }
    }
}

struct MacVoiceSettingsView: View {
    @ObservedObject var session: MacSession
    @State private var selectedVoiceId: String = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("Message Audio") {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Playback Speed", selection: $session.messagePlaybackSpeed) {
                            ForEach(MessagePlaybackSpeed.allCases, id: \.self) { speed in
                                Text(speed.displayTitle).tag(speed)
                            }
                        }
                        Text("For generated voice clips and saved recordings on this Mac.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("Hosted & System Voices") {
                    VStack(alignment: .leading, spacing: 10) {
                        if session.availableVoices.isEmpty {
                            Text("No voices loaded. Connect to a server or refresh to fetch available voices.")
                                .font(.callout)
                                .foregroundColor(.secondary)
                        } else {
                            Picker("Workspace Default Voice", selection: $selectedVoiceId) {
                                Text("Select a voice").tag("")
                                ForEach(session.availableVoices) { voice in
                                    Text(voice.label).tag(voice.id)
                                }
                            }
                            Button("Save Default Voice") {
                                guard !selectedVoiceId.isEmpty else { return }
                                Task { await session.setDefaultVoice(selectedVoiceId) }
                            }
                            .disabled(selectedVoiceId.isEmpty)
                        }
                        Button("Refresh Voices") {
                            Task { await session.refreshVoices() }
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if let banner = session.voiceRouteBanner {
                    GroupBox("Voice Status") {
                        Text(banner)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .task {
            await session.refreshVoices()
        }
    }
}

struct MacShortcutsSettingsView: View {
    @ObservedObject var session: MacSession
    @State private var refreshTick = 0

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                GroupBox("Global Hotkeys") {
                    VStack(alignment: .leading, spacing: 10) {
                        hotkeyRow(title: "Show or Hide BotFleet", action: .showOrHideBotFleet)
                        hotkeyRow(title: "Push to Talk", action: .pushToTalk)
                        if let error = session.hotkeyManager.inlineCollisionError {
                            Text(error)
                                .font(.caption)
                                .foregroundColor(.red)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("App Shortcuts") {
                    VStack(alignment: .leading, spacing: 6) {
                        shortcutRow("New Bot", "⌘N")
                        shortcutRow("Find in Conversation", "⌘F")
                        shortcutRow("Settings", "⌘,")
                        shortcutRow("Send Message", "⌘↩ or ↩")
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .id(refreshTick)
    }

    @ViewBuilder
    private func hotkeyRow(title: String, action: MacGlobalHotkeyAction) -> some View {
        let binding = session.hotkeyManager.binding(for: action)
        let isRecording: Bool = {
            if case .recording(let current) = session.hotkeyManager.recorderState {
                return current == action
            }
            return false
        }()
        HStack {
            Text(title)
                .font(.subheadline)
            Spacer()
            Text(isRecording ? "Press shortcut…" : (binding.isEnabled ? "Enabled" : "Off"))
                .font(.caption.monospaced())
                .foregroundColor(isRecording ? .accentColor : .secondary)
            Button(isRecording ? "Cancel" : "Record") {
                if isRecording {
                    session.hotkeyManager.handleRecordedKey(keyCode: MacGlobalHotkeyManager.escapeKeyCode, carbonModifiers: 0, isEscape: true)
                } else {
                    session.hotkeyManager.beginRecording(for: action)
                }
                refreshTick += 1
            }
            if binding.isEnabled {
                Button("Clear") {
                    session.hotkeyManager.clearShortcut(for: action)
                    refreshTick += 1
                }
            }
        }
    }

    private func shortcutRow(_ label: String, _ keys: String) -> some View {
        HStack {
            Text(label)
                .font(.callout)
            Spacer()
            Text(keys)
                .font(.caption.monospaced())
                .foregroundColor(.secondary)
        }
    }
}

struct MacFaultBannerStrip: View {
    @ObservedObject var session: MacSession

    var body: some View {
        if !session.activeFaultBanners.isEmpty {
            VStack(spacing: 6) {
                ForEach(session.activeFaultBanners) { fault in
                    HStack(spacing: 8) {
                        Image(systemName: fault.severity == .critical ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                            .foregroundColor(fault.severity == .critical ? .red : .orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(fault.source): \(fault.summary)")
                                .font(.caption.weight(.medium))
                            if let detail = fault.detail, !detail.isEmpty {
                                Text(detail)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer()
                        Button("Dismiss") {
                            Task { await session.dismissFaultBanner(id: fault.id) }
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.12))
                }
            }
        }
    }
}
