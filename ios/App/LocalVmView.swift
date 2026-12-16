import SwiftUI
import CompanionCore

/// Monitor and control the paired host's Local VM and configure whether bots
/// may SSH into the owner's Mac when needed.
struct LocalVmView: View {
    @EnvironmentObject var session: Session
    let vmHostGeneration: Int
    @State private var confirmingRestart = false
    @State private var confirmingStop = false
    @State private var confirmingRemove = false
    @State private var confirmingRemoteRestart = false
    @State private var confirmingRemoteStop = false
    @State private var confirmingRemoteRemove = false
    @State private var macSshSaveOutcome: PhoneWriteOutcome<ConfigStatus>?
    @State private var aliasDraft = ""
    @State private var initializedAlias = false

    private var hostName: String { session.vmControllerLabel }

    private var status: LocalVmStatus? { session.localVmStatus }
    private var remoteStatus: RemoteVmStatus? { session.remoteVmStatus }

    private var macSshEnabled: Bool {
        status?.allowMacSsh
            ?? false
    }

    private var currentAlias: String {
        let raw = status?.macSshAlias ?? "mac"
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "mac" : trimmed
    }

    var body: some View {
        if session.supportsMacHostControls {
            controls
        } else {
            ContentUnavailableView(
                "VM Controls Unavailable", systemImage: "desktopcomputer",
                description: Text("VM and Mac SSH controls are available from a Mac pairing.")
            )
            .navigationTitle("Virtual Machines")
        }
    }

    private var controls: some View {
        List {
            Section("Connection") {
                LabeledContent("BotFleet host", value: hostName)
            }

            Section {
                if let status {
                    LabeledContent("VM host", value: status.runtimeHostLabel)
                    LabeledContent("VM health", value: status.vmHealthLabel)
                    if let container = status.container {
                        LabeledContent("Container State", value: container.capitalized)
                    }
                    if let name = status.containerName, !name.isEmpty {
                        LabeledContent("Container Name", value: name)
                    }
                    if let runtime = status.runtime, !runtime.isEmpty {
                        LabeledContent("Runtime", value: runtime)
                    }
                    if let desktopReady = status.desktopReady {
                        LabeledContent("Desktop", value: desktopReady ? "ready" : "not ready")
                    }
                    if let mode = status.mode, !mode.isEmpty {
                        LabeledContent("Mode", value: mode)
                    }
                    if let problem = status.problem, !problem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(problem)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                } else if session.isRefreshingLocalVm {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Checking Local VM status…")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Pull down or tap Refresh to inspect the Local VM on the connected host.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let error = session.localVmError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                if let message = session.localVmActionMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Local VM")
            } footer: {
                Text("This VM runs on the BotFleet host, not on this iPhone. VM health does not check bot engines.")
            }

            Section("Local VM Controls · \(hostName)") {
                if let startAction = status?.startActionName {
                    Button {
                        Task {
                            guard session.vmHostGeneration == vmHostGeneration else { return }
                            await session.runLocalVmAction(startAction)
                        }
                    } label: {
                        Label(startAction == "run" ? "Create & Start VM" : "Start VM", systemImage: "play.fill")
                    }
                    .disabled(session.isControllingLocalVm)
                }

                Button {
                    confirmingRestart = true
                } label: {
                    Label("Restart VM", systemImage: "arrow.clockwise")
                }
                .disabled(session.isControllingLocalVm || !(status?.canRestart ?? false))

                Button {
                    confirmingStop = true
                } label: {
                    Label("Stop VM", systemImage: "stop.fill")
                }
                .disabled(session.isControllingLocalVm || !(status?.canStop ?? false))

                Button(role: .destructive) {
                    confirmingRemove = true
                } label: {
                    Label("Delete VM", systemImage: "trash")
                }
                .disabled(session.isControllingLocalVm || !(status?.canRemove ?? false))
            }

            Section {
                LabeledContent("Managed by", value: hostName)
                if let remoteStatus {
                    LabeledContent("VM health", value: remoteStatus.ready == true ? "VM ready" : remoteStatus.statusSummary)
                    if let container = remoteStatus.container {
                        LabeledContent("Container State", value: container.capitalized)
                    }
                    if let name = remoteStatus.containerName, !name.isEmpty {
                        LabeledContent("Container Name", value: name)
                    }
                    if let desktopReady = remoteStatus.desktopReady {
                        LabeledContent("Desktop", value: desktopReady ? "ready" : "not ready")
                    }
                    if let problem = remoteStatus.problem, !problem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(problem)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                } else if session.isRefreshingRemoteVm {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Checking Remote / Cloud VM status…")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text("Pull down or tap Refresh to inspect the Remote / Cloud VM on the connected host.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                if let error = session.remoteVmError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                if let message = session.remoteVmActionMessage {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Remote / Cloud VM")
            } footer: {
                Text("The BotFleet host manages this VM on a separate configured VPS.")
            }

            Section("Remote VM Controls · \(hostName)") {
                if let startAction = remoteStatus?.startActionName {
                    Button {
                        Task {
                            guard session.vmHostGeneration == vmHostGeneration else { return }
                            await session.runRemoteVmAction(startAction)
                        }
                    } label: {
                        Label(startAction == "provision" ? "Create & Start Remote VM" : "Start Remote VM", systemImage: "play.fill")
                    }
                    .disabled(session.isControllingRemoteVm)
                }

                Button {
                    confirmingRemoteRestart = true
                } label: {
                    Label("Restart Remote VM", systemImage: "arrow.clockwise")
                }
                .disabled(session.isControllingRemoteVm || !(remoteStatus?.canRestart ?? false))

                Button {
                    confirmingRemoteStop = true
                } label: {
                    Label("Stop Remote VM", systemImage: "stop.fill")
                }
                .disabled(session.isControllingRemoteVm || !(remoteStatus?.canStop ?? false))

                Button(role: .destructive) {
                    confirmingRemoteRemove = true
                } label: {
                    Label("Delete Remote VM", systemImage: "trash")
                }
                .disabled(session.isControllingRemoteVm || !(remoteStatus?.canRemove ?? false))
            }

            Section {
                Toggle("Allow Bots to SSH to Mac", isOn: Binding(
                    get: { macSshEnabled },
                    set: { next in
                        Task {
                            guard session.vmHostGeneration == vmHostGeneration else { return }
                            macSshSaveOutcome = await session.setMacSshEnabled(next, alias: aliasDraft.isEmpty ? nil : aliasDraft)
                        }
                    }
                ))

                .disabled(status == nil)

                if macSshEnabled {
                    HStack {
                        Text("SSH Host Alias")
                        Spacer()
                        TextField("mac", text: $aliasDraft)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit {
                                let trimmed = aliasDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                                Task {
                                    guard session.vmHostGeneration == vmHostGeneration else { return }
                                    macSshSaveOutcome = await session.setMacSshEnabled(true, alias: trimmed.isEmpty ? "mac" : trimmed)
                                }
                            }
                    }
                }

                if case .failed(let message) = macSshSaveOutcome, let message {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.red)
                } else if case .needsMacUpdate = macSshSaveOutcome {
                    Text("Update the BotFleet host first to toggle Mac SSH from mobile.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Mac Access Settings · \(hostName)")
            } footer: {
                Text("When enabled, bots are told they can run non-interactive `ssh \(currentAlias)` commands to reach your Mac whenever needed for macOS-only tasks.")
            }
        }
        .navigationTitle("Virtual Machines")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task {
                        async let local: Void = session.refreshLocalVmStatus()
                        async let remote: Void = session.refreshRemoteVmStatus()
                        _ = await (local, remote)
                    }
                } label: {
                    if session.isRefreshingLocalVm || session.isControllingLocalVm || session.isRefreshingRemoteVm || session.isControllingRemoteVm {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(session.isRefreshingLocalVm || session.isControllingLocalVm || session.isRefreshingRemoteVm || session.isControllingRemoteVm)
                .accessibilityLabel("Refresh VM Status")
            }
        }
        .refreshable {
            async let local: Void = session.refreshLocalVmStatus()
            async let remote: Void = session.refreshRemoteVmStatus()
            _ = await (local, remote)
        }
        .task {
            if !initializedAlias {
                aliasDraft = currentAlias
                initializedAlias = true
            }
            async let local: Void = session.refreshLocalVmStatus()
            async let remote: Void = session.refreshRemoteVmStatus()
            _ = await (local, remote)
        }
        .confirmationDialog("Restart Local VM on \(hostName)?", isPresented: $confirmingRestart, titleVisibility: .visible) {
            Button("Restart VM", role: .destructive) {
                Task {
                    guard session.vmHostGeneration == vmHostGeneration else { return }
                    await session.runLocalVmAction("restart")
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Active desktop work in the VM may be interrupted.")
        }
        .confirmationDialog("Stop Local VM on \(hostName)?", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop VM", role: .destructive) {
                Task {
                    guard session.vmHostGeneration == vmHostGeneration else { return }
                    await session.runLocalVmAction("stop")
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Bots will pause desktop actions until the VM is started again.")
        }
        .confirmationDialog("Delete Local VM on \(hostName)?", isPresented: $confirmingRemove, titleVisibility: .visible) {
            Button("Delete VM", role: .destructive) {
                Task {
                    guard session.vmHostGeneration == vmHostGeneration else { return }
                    await session.runLocalVmAction("remove")
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Files and browser sign-ins in the durable workspace will remain.")
        }
        .confirmationDialog("Restart Remote VM managed by \(hostName)?", isPresented: $confirmingRemoteRestart, titleVisibility: .visible) {
            Button("Restart Remote VM", role: .destructive) {
                Task {
                    guard session.vmHostGeneration == vmHostGeneration else { return }
                    await session.runRemoteVmAction("restart")
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Active desktop work in the Remote / Cloud VM may be interrupted.")
        }
        .confirmationDialog("Stop Remote VM managed by \(hostName)?", isPresented: $confirmingRemoteStop, titleVisibility: .visible) {
            Button("Stop Remote VM", role: .destructive) {
                Task {
                    guard session.vmHostGeneration == vmHostGeneration else { return }
                    await session.runRemoteVmAction("stop")
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Bots will pause Remote / Cloud VM actions until it is started again.")
        }
        .confirmationDialog("Delete Remote VM managed by \(hostName)?", isPresented: $confirmingRemoteRemove, titleVisibility: .visible) {
            Button("Delete Remote VM", role: .destructive) {
                Task {
                    guard session.vmHostGeneration == vmHostGeneration else { return }
                    await session.runRemoteVmAction("remove")
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The managed VPS container will be removed and can be recreated later.")
        }
    }
}
