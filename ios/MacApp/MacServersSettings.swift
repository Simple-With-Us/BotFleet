import SwiftUI
import CompanionCore

private enum ServerEditor: Identifiable {
    case add, local(HostRecord), address(HostRecord), rename(HostRecord), test(HostRecord)
    var id: String {
        switch self {
        case .add: return "add"
        case .local: return "local"
        case .address(let host): return "address-\(host.id)"
        case .rename(let host): return "rename-\(host.id)"
        case .test(let host): return "test-\(host.id)"
        }
    }
}

struct MacServersSettings: View {
    @ObservedObject var coordinator: ServersCoordinator
    /// The host the chat window shows right now (BF-2721).
    let shown: MacWindowRoute
    let onLocalSaved: (HostRecord) -> Void
    let onShow: (HostRecord) -> Void
    @AppStorage(MacWindowStartupChoice.defaultsKey) private var startupHost =
        MacWindowStartupChoice.currentPlacement.storedValue
    @State private var editor: ServerEditor?
    @State private var removing: HostRecord?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            startupPicker
            Divider()
            Text("Choose which host’s chats to open in this window.")
                .font(.callout).foregroundStyle(.secondary)
            //  This Mac IS a host, so the empty state belongs to an empty
            //  list.  The old check asked whether every host is local and
            //  said "No server added" while listing This Mac.
            if coordinator.hosts.isEmpty {
                Text("No server added.\u{00A0} BotFleet runs on this Mac.\u{00A0} Add a server if you have one.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    ForEach(coordinator.hosts) { host in
                        VStack(alignment: .leading, spacing: 6) {
                            Label(host.name, systemImage: host.isLocal ? "desktopcomputer" : "server.rack")
                                .font(.headline)
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(host.origin.url.absoluteString)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                                    .accessibilityLabel("Desktop address for \(host.name)")
                                    .accessibilityValue(host.origin.url.absoluteString)
                                    .help("Use this address to open chats from the Mac app.\u{00A0} Get phone pairing addresses in Phone settings.")
                                if !host.isLocal, host.hostId != nil || coordinator.canEditAddress(for: host) {
                                    let reason = host.hostId == nil ? nil : coordinator.addressEditingReason(host)
                                    Button("Edit URL…", systemImage: "pencil") { editor = .address(host) }
                                        .buttonStyle(.borderless)
                                        .controlSize(.small)
                                        .fixedSize()
                                        .disabled(reason != nil)
                                        .accessibilityLabel("Edit Desktop Server URL for \(host.name)")
                                        .help(reason ?? addressEditingHelp(for: host))
                                }
                            }
                            Text(coordinator.statuses[host.id] ?? (host.isLocal ? "Used by this app" : "Not tested in this session"))
                                .font(.callout).textSelection(.enabled)
                            if !host.isLocal {
                                Group {
                                    if let date = coordinator.lastReached(host) {
                                        Text("Last Reached \(date, format: .dateTime.month(.abbreviated).day().year().hour().minute())")
                                    } else {
                                        Text("No Contact Time Recorded")
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            HStack {
                                if host.isLocal {
                                    Button("Edit Address…") { editor = .local(host) }
                                        .help("Change the local address this app uses to reach BotFleet Server.")
                                } else {
                                    Button("Rename…") { editor = .rename(host) }
                                        .help("Change how this server is named in BotFleet.")
                                }
                                Button("Test") {
                                    if host.isLocal { coordinator.test(host) } else { editor = .test(host) }
                                }
                                .disabled(coordinator.testing.contains(host.id))
                                .help("Verify BotFleet can connect to this server.")
                                if coordinator.testing.contains(host.id) {
                                    Button("Cancel Test") { coordinator.cancelTest(host.id) }
                                        .help("Stop the current connection check.")
                                }
                                if !host.isLocal {
                                    Button("Remove…", role: .destructive) { removing = host }
                                        .disabled(coordinator.removalReason(host) != nil)
                                        .help(coordinator.removalReason(host) ?? "Forget the address and token")
                                }
                            }
                            // The window shows one host at a time (BF-2721).  A
                            // server connects with the token saved when it was
                            // tested, so one never tested cannot be shown yet.
                            let selected = shown.shows(host)
                            let remoteConnection = coordinator.remoteChatConnection(id: host.id)
                            if selected {
                                Text("Selected Host")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel("\(host.name) is selected for chats")
                            }
                            if !selected || remoteConnection != nil {
                                let untested = !host.isLocal && host.hostId == nil
                                let title = host.isLocal ? "Open This Mac’s Chats" : (selected ? "Retry Server Chats" : "Open Server Chats")
                                Button(title) {
                                    if host.isLocal {
                                        onShow(host)
                                    } else if let current = coordinator.remoteChatConnection(id: host.id) {
                                        onShow(current)
                                    }
                                }
                                .disabled(!host.isLocal && remoteConnection == nil)
                                .accessibilityLabel(selected ? "Retry chats from \(host.name)" : "Open chats from \(host.name)")
                                .help(showHelp(host, untested: untested))
                            }
                            if !host.isLocal,
                               let reason = (host.hostId == nil ? nil : coordinator.addressEditingReason(host))
                                   ?? coordinator.removalReason(host) {
                                Text(reason).font(.caption).foregroundStyle(.secondary)
                            }
                            Divider()
                        }
                    }
                }
            }.disabled(!coordinator.isLoaded)
            Button("Add A Server…") { editor = .add }
                .disabled(!coordinator.isLoaded)
                .help("Save another BotFleet Server to use from this Mac.")
            if !coordinator.isLoaded {
                Button("Reload Servers") { Task { await coordinator.load() } }
                    .help("Retry loading the servers saved on this Mac.")
            }
            if let error = coordinator.errorMessage {
                Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            }
        }
        .disabled(coordinator.isBusy)
        .task { await coordinator.load() }
        .sheet(item: $editor) { selection in
            ServerEditorSheet(editor: selection, coordinator: coordinator, onLocalSaved: onLocalSaved)
        }
        .confirmationDialog("Remove Server?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            if let host = removing {
                Button("Remove Server", role: .destructive) { Task { await coordinator.remove(host); removing = nil } }
            }
        } message: {
            Text("Removing this server keeps its finished job history on this Mac and forgets its address and token.")
        }
    }

    private var startupPicker: some View {
        let choice = MacWindowStartupChoice(storedValue: startupHost)
        let startupServers = MacWindowRoute.startupServers(in: coordinator.hosts)
        let target = MacWindowRoute.launchTarget(hosts: coordinator.hosts, placement: coordinator.placement, startup: choice)
        return VStack(alignment: .leading, spacing: 4) {
            Picker("Open Chats On Startup", selection: Binding(
                get: { choice },
                set: { startupHost = $0.storedValue }
            )) {
                Text("Use Current Placement").tag(MacWindowStartupChoice.currentPlacement)
                Text("This Mac").tag(MacWindowStartupChoice.thisMac)
                ForEach(startupServers) { host in
                    Text(MacWindowRoute.menuLabel(host, in: coordinator.hosts))
                        .tag(MacWindowStartupChoice.server(id: host.id))
                }
                if case .server(let id) = choice, !startupServers.contains(where: { $0.id == id }) {
                    let name = coordinator.hosts.first(where: { $0.id == id })?.name ?? "Selected Server"
                    Text("\(name) (Unavailable)").tag(choice)
                }
            }
            .pickerStyle(.menu)
            .disabled(!coordinator.isLoaded)
            .help("Choose the host for the chat window when BotFleet launches.")
            Text("Applies the next time you launch BotFleet.")
                .font(.caption).foregroundStyle(.secondary)
            if coordinator.isLoaded, case .unavailableServer(_, let reason)? = target {
                Text(reason)
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func addressEditingHelp(for host: HostRecord) -> String {
        if host.hostId == nil { return "Edit the saved Desktop Server URL.\u{00A0} Test the server separately." }
        return "Verify this server at a new Desktop Server URL using a fresh token."
    }

    private func showHelp(_ host: HostRecord, untested: Bool) -> String {
        if untested { return "Test this server first to open its chats." }
        return host.isLocal
            ? "Open chats from This Mac in the current window."
            : "Open chats from \(host.name) in the current window."
    }
}

private struct ServerEditorSheet: View {
    let editor: ServerEditor
    @ObservedObject var coordinator: ServersCoordinator
    let onLocalSaved: (HostRecord) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var address = ""
    @State private var port = 8799
    @State private var token = ""
    @State private var savingAddress = false
    @State private var addressError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch editor {
            case .add:
                Text("Add A Server").font(.headline)
                TextField("Name", text: $name)
                TextField("Desktop Server URL", text: $address)
                Text("Enter the server’s desktop HTTPS URL, including its port if required.\u{00A0} The phone pairing address is in Settings → Phone.\u{00A0} You can enter a token when you test the server.")
                    .font(.caption)
            case .local:
                Text("This Mac Address").font(.headline)
                TextField("Host", text: $address)
                TextField("Port", value: $port, format: .number.grouping(.never))
                Text("Use the loopback address and port for this Mac’s desktop server.\u{00A0} The phone pairing address is in Settings → Phone.")
                    .font(.caption)
            case .address(let host):
                Text("Edit Desktop Server URL").font(.headline)
                TextField("Desktop Server URL", text: $address)
                Text(host.hostId == nil
                     ? "Enter the server’s desktop HTTPS URL, including its port if required.\u{00A0} After saving, use Test to verify the connection."
                     : "Enter the new desktop HTTPS URL for this server, including its port if required.")
                    .font(.caption)
                if needsFreshToken(for: host) {
                    SecureField("Fresh Server Token", text: $token)
                    Text("Use a fresh token for the new URL.\u{00A0} The saved address changes after the same server is verified.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            case .rename:
                Text("Rename Server").font(.headline)
                TextField("Name", text: $name)
            case .test(let host):
                Text("Test \(host.name)").font(.headline)
                SecureField("Server Token", text: $token)
                Text(host.hostId == nil ? "Enter a fresh token to verify this server's identity and save it securely." : "Leave empty to use this server's saved token.").font(.caption)
            }
            if let error = editorError { Text(error).foregroundStyle(.red).font(.caption) }
            HStack {
                if savingAddress {
                    ProgressView().controlSize(.small).accessibilityLabel("Saving Server Address")
                }
                Spacer()
                Button("Cancel", role: .cancel) {
                    token = ""
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .help("Close the server editor without saving")
                Button(actionTitle) { submit() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(coordinator.isBusy)
                    .help(actionHelp)
            }
        }
        .disabled(savingAddress)
        .interactiveDismissDisabled(savingAddress)
        .padding(24).frame(width: 430)
        .onAppear {
            switch editor {
            case .local(let host): address = host.origin.url.host ?? "127.0.0.1"; port = host.origin.url.port ?? 80
            case .address(let host): address = host.origin.url.absoluteString
            case .rename(let host): name = host.name
            default: break
            }
        }
        .onChange(of: address) { _, _ in
            if case .address = editor {
                token = ""
                addressError = nil
            }
        }
        .onDisappear { token = "" }
    }

    private var editorError: String? {
        if case .address = editor { return addressError }
        return coordinator.errorMessage
    }

    private func needsFreshToken(for host: HostRecord) -> Bool {
        guard host.hostId != nil, let origin = try? HostOrigin(address) else { return false }
        return origin != host.origin
    }

    private var actionTitle: String {
        switch editor {
        case .test: "Test"
        case .address(let host) where needsFreshToken(for: host): "Verify And Save"
        default: "Save"
        }
    }

    private var actionHelp: String {
        switch editor {
        case .add: return "Save this server’s address so you can test the connection."
        case .local: return "Use this address to connect to the server on this Mac."
        case .address(let host):
            return needsFreshToken(for: host)
                ? "Verify the same server with a fresh token before saving this address."
                : "Save the Desktop Server URL."
        case .rename: return "Use this name for the server in BotFleet."
        case .test: return "Verify the server’s identity and save the token if the check succeeds."
        }
    }

    private func submit() {
        guard !coordinator.isBusy, !savingAddress else { return }
        if case .address(let host) = editor {
            let newAddress = address
            let freshToken = needsFreshToken(for: host) && !token.isEmpty ? RedactedSecret(token) : nil
            token = ""
            addressError = nil
            savingAddress = true
            Task {
                let saved: Bool
                if host.hostId == nil {
                    saved = await coordinator.updateUntestedAddress(host, origin: newAddress)
                } else {
                    saved = await coordinator.repairAddress(host, origin: newAddress, token: freshToken)
                }
                savingAddress = false
                if saved { dismiss() }
                else { addressError = coordinator.errorMessage ?? "Could not save this address.\u{00A0} Try again." }
            }
            return
        }
        if case .test(let host) = editor {
            let secret = token.isEmpty ? nil : RedactedSecret(token)
            token = ""
            coordinator.test(host, token: secret); dismiss(); return
        }
        Task {
            let saved: Bool
            switch editor {
            case .add: saved = await coordinator.add(name: name, origin: address)
            case .address: saved = false
            case .rename(let host): saved = await coordinator.rename(host, name: name)
            case .local:
                let origin = "http://\(Connection.urlHost(address)):\(port)"
                if let host = await coordinator.updateThisMac(origin: origin) { onLocalSaved(host); saved = true }
                else { saved = false }
            case .test: saved = false
            }
            token = ""
            if saved { dismiss() }
        }
    }
}
