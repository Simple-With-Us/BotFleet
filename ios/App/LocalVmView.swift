import SwiftUI
import CompanionCore

/// Monitor and control the paired host's Local VM and configure whether bots
/// may SSH into the owner's Mac when needed.
struct LocalVmView: View {
    @EnvironmentObject var session: Session
    @State private var confirmingRestart = false
    @State private var confirmingStop = false
    @State private var confirmingRemove = false
    @State private var macSshSaveOutcome: PhoneWriteOutcome<ConfigStatus>?
    @State private var aliasDraft = ""
    @State private var initializedAlias = false

    private var status: LocalVmStatus? { session.localVmStatus }

    private var macSshEnabled: Bool {
        session.config?.localVm?.allowMacSsh
            ?? status?.allowMacSsh
            ?? false
    }

    private var currentAlias: String {
        let raw = session.config?.localVm?.macSshAlias ?? status?.macSshAlias ?? "mac"
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "mac" : trimmed
    }

    var body: some View {
        List {
            Section {
                if let status {
                    LabeledContent("Status", value: status.statusSummary)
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
            }

            Section("Controls") {
                if let startAction = status?.startActionName {
                    Button {
                        Task { await session.runLocalVmAction(startAction) }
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
                Toggle("Allow Bots to SSH to Mac", isOn: Binding(
                    get: { macSshEnabled },
                    set: { next in
                        Task {
                            macSshSaveOutcome = await session.setMacSshEnabled(next, alias: aliasDraft.isEmpty ? nil : aliasDraft)
                        }
                    }
                ))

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
                Text("Mac Access")
            } footer: {
                Text("When enabled, bots are told they can run non-interactive `ssh \(currentAlias)` commands to reach your Mac whenever needed for macOS-only tasks.")
            }
        }
        .navigationTitle("Local VM")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await session.refreshLocalVmStatus() }
                } label: {
                    if session.isRefreshingLocalVm || session.isControllingLocalVm {
                        ProgressView()
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .disabled(session.isRefreshingLocalVm || session.isControllingLocalVm)
                .accessibilityLabel("Refresh Local VM Status")
            }
        }
        .refreshable {
            await session.refreshLocalVmStatus()
        }
        .task {
            if !initializedAlias {
                aliasDraft = currentAlias
                initializedAlias = true
            }
            await session.refreshLocalVmStatus()
        }
        .confirmationDialog("Restart Local VM?", isPresented: $confirmingRestart, titleVisibility: .visible) {
            Button("Restart VM", role: .destructive) {
                Task { await session.runLocalVmAction("restart") }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Active desktop work in the VM may be interrupted.")
        }
        .confirmationDialog("Stop Local VM?", isPresented: $confirmingStop, titleVisibility: .visible) {
            Button("Stop VM", role: .destructive) {
                Task { await session.runLocalVmAction("stop") }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Bots will pause desktop actions until the VM is started again.")
        }
        .confirmationDialog("Delete Local VM?", isPresented: $confirmingRemove, titleVisibility: .visible) {
            Button("Delete VM", role: .destructive) {
                Task { await session.runLocalVmAction("remove") }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Files and browser sign-ins in the durable workspace will remain.")
        }
    }
}
