import CompanionCore
import SwiftUI

/// The Lifecycle settings section:  what the harness is doing right now, the
/// Local VM controls, and whether the server starts at login.
///
/// This is the product half of the Decision 1 Option C split (BF-2688):  the
/// surface BotFleet Control's menu bar carried, moved into the one app a
/// BotFleet user downloads.  Nothing fleet-administrative appears here — the
/// twelve-row services list, pm2 rows and the process monitor belong to
/// Muster, not to this product.
struct MacLifecycleSettingsView: View {
    @ObservedObject var session: MacSession

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            statusGroup
            serverGroup
            vmGroup
            startupGroup
            if let errorMessage = session.controlStatusError {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundColor(.red)
            }
            if let startupError = session.startupPolicyErrorMessage {
                Text(startupError)
                    .font(.caption)
                    .foregroundColor(.red)
            }
        }
        .task {
            if session.localVmStatus == nil && !session.isRefreshingLocalVm {
                await session.refreshLocalVmStatus()
            }
            if session.remoteVmStatus == nil && !session.isRefreshingRemoteVm {
                await session.refreshRemoteVmStatus()
            }
        }
    }

    private var controllerHostLabel: String {
        session.shownHost.endpointLabel(thisMacLabel: "This Mac")
    }

    // MARK: - Start Server

    /// Start the installed harness on request (BF-2700).
    ///
    /// The button is enabled on the same three facts the control's own fence
    /// asks for, and the sentence that says why it is not offered is shown in
    /// its place, so a greyed-out control never leaves the section silent.
    /// The outcome of the last attempt is shown instead of the refusal, and
    /// only while one applies:  the same sentence twice reads like two things
    /// happened.
    private var serverGroup: some View {
        GroupBox("Start BotFleet on This Mac") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Button("Start Server") {
                        Task { await session.startServer() }
                    }
                    .disabled(session.startServerRefusal != nil)
                    .help(session.startServerRefusal ?? "Launch the BotFleet Server installed on this Mac.")
                    if session.isStartingServer {
                        ProgressView().controlSize(.small)
                    }
                    Spacer()
                }
                if let outcome = session.startServerDisplayMessage {
                    Text(outcome)
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else if let refusal = session.startServerRefusal {
                    Text(refusal)
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text("Nothing is listening on the harness port, so the server can be started from here.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Server Status

    private var statusGroup: some View {
        GroupBox("BotFleet Status · \(MacWindowRoute.loopbackLifecycleHostLabel)") {
            VStack(alignment: .leading, spacing: 8) {
                if let status = session.controlStatus {
                    row("Active bots", "\(status.activeBotCount ?? 0)")
                    row("Local VMs running", "\(status.runningVMCount)")
                    if let blocking = status.blockingWorkSummary {
                        row("Work in flight", blocking)
                    }
                    if let build = status.serverBuild {
                        row("Server build", build.build ?? build.version ?? "unknown")
                    }
                } else if session.controlStatusError != nil {
                    Text("The server has not answered yet.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text("Reading the server status…")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                HStack {
                    Button("Refresh") {
                        Task { await session.refreshControlStatus() }
                    }
                    .disabled(session.isRefreshingControlStatus)
                    .help("Read the latest server status, active bots, and virtual machines.")
                    Spacer()
                }
                .padding(.top, 4)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Local VM

    @ViewBuilder
    private var vmGroup: some View {
        let presentedRoute = session.shownHost
        GroupBox("Local VM · \(controllerHostLabel)") {
            VStack(alignment: .leading, spacing: 8) {
                if let vm = session.localVmStatus {
                    row("VM host", vm.runtimeHostLabel)
                    HStack {
                        Text(vm.vmHealthLabel)
                            .font(.subheadline.weight(.medium))
                        if let name = vm.containerName, !name.isEmpty {
                            Text("· \(name)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("Refresh") {
                            Task { await session.refreshLocalVmStatus() }
                        }
                        .disabled(session.isRefreshingLocalVm || session.isControllingLocalVm)
                    }
                    HStack {
                        if let startAction = vm.startActionName {
                            Button(startAction == "run" ? "Create & Start VM" : "Start VM") {
                                Task {
                                    guard session.shownHost == presentedRoute else { return }
                                    await session.runLocalVmAction(startAction)
                                }
                            }
                            .disabled(session.isControllingLocalVm)
                        }
                        Button("Restart VM") {
                            Task {
                                guard session.shownHost == presentedRoute else { return }
                                await session.runLocalVmAction("restart")
                            }
                        }
                        .disabled(!vm.canRestart || session.isControllingLocalVm)
                        Button("Stop VM", role: .destructive) {
                            Task {
                                guard session.shownHost == presentedRoute else { return }
                                await session.runLocalVmAction("stop")
                            }
                        }
                        .disabled(!vm.canStop || session.isControllingLocalVm)
                        if session.isControllingLocalVm || session.isRefreshingLocalVm {
                            ProgressView().controlSize(.small)
                        }
                        Spacer()
                    }
                    if let problem = vm.problem, !problem.isEmpty {
                        Text(problem)
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                } else if let status = session.shownHost.loopbackVmFallback(session.controlStatus) {
                    let canStart = status.canStartSharedVM
                    let canRestart = status.canRestartSharedVM
                    let canStop = status.runningVMCount > 0
                    HStack {
                        Button("Start Shared VM") {
                            Task { await session.startSharedVM() }
                        }
                        .disabled(!canStart || session.isControllingVM)
                        .help("Make the shared virtual machine available to bots.")
                        Button("Restart Shared VM") {
                            Task { await session.restartSharedVM() }
                        }
                        .disabled(!canRestart || session.isControllingVM)
                        .help("Recreate and restart the shared Local VM.")
                        Button("Stop Local VMs…", role: .destructive) {
                            Task { await session.stopLocalVMs() }
                        }
                        .disabled(!canStop || session.isControllingVM)
                        .help(canStop ? "Stop every virtual machine managed by this server." : "No local virtual machines are running.")
                        if session.isControllingVM {
                            ProgressView().controlSize(.small)
                        }
                        Spacer()
                    }
                } else {
                    missingVmStatus(
                        refreshing: session.isRefreshingLocalVm,
                        failure: session.localVmError
                    ) { await session.refreshLocalVmStatus() }
                }

                Text("VM health does not check whether bot engines are installed inside it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                let macSshOn = session.localVmStatus?.allowMacSsh ?? false
                let macAlias = session.localVmStatus?.macSshAlias ?? "mac"
                Toggle("Allow Bots to SSH to Mac (`ssh \(macAlias)`)", isOn: Binding(
                    get: { macSshOn },
                    set: { next in
                        Task {
                            guard session.shownHost == presentedRoute else { return }
                            await session.setMacSshEnabled(next, alias: macAlias)
                        }
                    }
                ))
                .disabled(session.status == .disconnected || session.localVmStatus == nil)

                if let message = session.localVmActionMessage ?? (session.shownHost.isServer ? nil : session.vmActionMessage) {
                    Text(message)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if let error = session.localVmError {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }

        GroupBox("Remote / Cloud VM") {
            VStack(alignment: .leading, spacing: 8) {
                row("Managed by", controllerHostLabel)
                Text("This VM runs on a separate configured VPS.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let remote = session.remoteVmStatus {
                    HStack {
                        Text(remote.ready == true ? "VM ready" : remote.statusSummary)
                            .font(.subheadline.weight(.medium))
                        if let alias = remote.sshAlias, !alias.isEmpty {
                            Text("· \(alias)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        if let name = remote.containerName, !name.isEmpty {
                            Text("· \(name)")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("Refresh") {
                            Task { await session.refreshRemoteVmStatus() }
                        }
                        .disabled(session.isRefreshingRemoteVm || session.isControllingRemoteVm)
                    }
                    HStack {
                        if let startAction = remote.startActionName {
                            Button(startAction == "provision" ? "Create & Start Remote VM" : "Start Remote VM") {
                                Task {
                                    guard session.shownHost == presentedRoute else { return }
                                    await session.runRemoteVmAction(startAction)
                                }
                            }
                            .disabled(session.isControllingRemoteVm)
                        }
                        Button("Restart Remote VM") {
                            Task {
                                guard session.shownHost == presentedRoute else { return }
                                await session.runRemoteVmAction("restart")
                            }
                        }
                        .disabled(!remote.canRestart || session.isControllingRemoteVm)
                        Button("Stop Remote VM", role: .destructive) {
                            Task {
                                guard session.shownHost == presentedRoute else { return }
                                await session.runRemoteVmAction("stop")
                            }
                        }
                        .disabled(!remote.canStop || session.isControllingRemoteVm)
                        if session.isControllingRemoteVm || session.isRefreshingRemoteVm {
                            ProgressView().controlSize(.small)
                        }
                        Spacer()
                    }
                    if let problem = remote.problem, !problem.isEmpty {
                        Text(problem)
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                } else if let status = session.shownHost.loopbackVmFallback(session.controlStatus) {
                    let canStart = status.canStartSharedRemoteVM
                    let canRestart = status.canRestartSharedRemoteVM
                    let canStop = status.runningRemoteVMCount > 0
                    HStack {
                        Button("Refresh") {
                            Task { await session.refreshRemoteVmStatus() }
                        }
                        .disabled(session.isRefreshingRemoteVm || session.isControllingRemoteVm)
                        Button("Start Remote VM") {
                            Task { await session.startSharedRemoteVM() }
                        }
                        .disabled(!canStart || session.isControllingVM)
                        .help("Start the shared Remote / Cloud VM.")
                        Button("Restart Remote VM") {
                            Task { await session.restartSharedRemoteVM() }
                        }
                        .disabled(!canRestart || session.isControllingVM)
                        .help("Restart the shared Remote / Cloud VM.")
                        Button("Stop Remote VMs…", role: .destructive) {
                            Task { await session.stopRemoteVMs() }
                        }
                        .disabled(!canStop || session.isControllingVM)
                        .help(canStop ? "Stop every Remote / Cloud VM managed by this server." : "No remote virtual machines are running.")
                        if session.isControllingVM || session.isRefreshingRemoteVm {
                            ProgressView().controlSize(.small)
                        }
                        Spacer()
                    }
                } else {
                    missingVmStatus(
                        refreshing: session.isRefreshingRemoteVm,
                        failure: session.remoteVmError
                    ) { await session.refreshRemoteVmStatus() }
                }

                if let message = session.remoteVmActionMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if let error = session.remoteVmError {
                    Text(error)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func missingVmStatus(
        refreshing: Bool,
        failure: String?,
        refresh: @escaping @MainActor () async -> Void
    ) -> some View {
        HStack {
            if refreshing { ProgressView().controlSize(.small) }
            Text(refreshing ? "Reading status from \(controllerHostLabel)…" :
                    (failure == nil ? "No VM status from \(controllerHostLabel) yet." : "Status unavailable from \(controllerHostLabel)."))
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button("Refresh") {
                Task { await refresh() }
            }
            .disabled(refreshing)
        }
    }

    // MARK: - Startup Policy

    private var startupGroup: some View {
        GroupBox("Startup") {
            VStack(alignment: .leading, spacing: 8) {
                if session.supportsStartupPolicy {
                    Toggle(
                        "Start Server At Login",
                        isOn: Binding(
                            get: { session.startupPolicy.startsAtLogin },
                            set: { session.setStartsAtLogin($0) }
                        )
                    )
                    .help("Launch the local BotFleet Server automatically when you sign in to macOS.")
                    Text(
                        session.startupPolicy.isExplicit
                            ? "The wrapper starts the server at login because this setting says so."
                            : "The install's default stands:  the server starts at login until this setting is changed."
                    )
                    .font(.caption)
                    .foregroundColor(.secondary)
                } else {
                    Text(MacStartupPolicyError.updateRequired.localizedDescription)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundColor(.secondary)
            Spacer()
            Text(value).monospacedDigit()
        }
    }
}
