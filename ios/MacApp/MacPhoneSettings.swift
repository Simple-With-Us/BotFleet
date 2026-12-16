import SwiftUI
import CompanionCore
#if canImport(AppKit)
import AppKit
#endif
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(CoreImage.CIFilterBuiltins)
import CoreImage.CIFilterBuiltins
#endif

/// Settings > Phone (BF-2652): pairing, devices, and routes.
///
/// The tab is read-only except for the listener toggle (owned by
/// `MacSession`), pairing windows, and revocation. It never renders
/// credentials except the active pairing code and invite, which die with
/// their window: device rows come from `publicDevice`, which carries no
/// push token by construction.
///
/// Below the Mac's own cards sits the server's: the same code, QR, phones
/// and routes, answered by the server's companion bridge through the owner
/// gate on the origin this Mac is enrolled on (`ServerPairingCard`). It
/// needs no listener on this Mac and follows the server the saved placement
/// names, or the one server this Mac is enrolled on.
struct MacPhoneSettings: View {
    @ObservedObject var session: MacSession
    @ObservedObject private var servers: ServersCoordinator

    @State private var serverPairing: ServerPairingTarget?

    private struct ServerPairingTarget {
        let host: HostRecord
        let backend: ServerBridgePairingBackend
    }

    private struct ServerPairingRoute: Equatable {
        let hosts: [HostRecord]
        let placedServerID: String?
        let isAvailable: Bool
    }

    init(session: MacSession) {
        self.session = session
        self._servers = ObservedObject(wrappedValue: session.servers)
    }

    @State private var devices: [PairedDevice] = []
    @State private var window: NativePairingWindow?
    @State private var inviteURL: URL?
    @State private var routes: [PhoneRouteRow] = []
    @State private var serverName: String = ""
    @State private var errorMessage: String?
    @State private var renderedQR: NSImage? = nil
    @State private var renderedQRKey: String? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox("Phone Pairing") {
                    VStack(alignment: .leading, spacing: 12) {
                        Toggle(
                            "Allow Phone Pairing",
                            isOn: Binding(
                                get: { session.companionListenerEnabled },
                                set: { newValue in
                                    Task { await session.setCompanionListenerEnabled(newValue) }
                                }
                            )
                        )
                        .help("Allow the BotFleet iPhone app to connect to this Mac.")
                        Text(session.companionListenerState.summary)
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                if session.companionListenerEnabled {
                    pairingCard
                    devicesCard
                    routesCard
                } else {
                    Text("Turn on phone pairing to show a code and QR.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                if let serverPairing, isCurrentPairingHost(serverPairing.host) {
                    ServerPairingCard(backend: serverPairing.backend, title: serverPairing.host.name)
                        .id(ObjectIdentifier(serverPairing.backend))
                } else if servers.isLoaded {
                    Text("No server to pair a phone with.\u{00A0} Add one under Servers.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundColor(.red)
                }
            }
            .padding(24)
        }
        .task(id: session.companionListenerEnabled) { await reload() }
        .task(id: ServerPairingRoute(
            hosts: servers.hosts, placedServerID: servers.placement.saved.serverID,
            isAvailable: preferredPairingHost.map(isCurrentPairingHost) == true
        )) {
            await prepareServerPairing()
        }
    }

    private var preferredPairingHost: HostRecord? {
        let remote = servers.hosts.filter { !$0.isLocal }
        return remote.first(where: { $0.id == servers.placement.saved.serverID }) ?? remote.first
    }

    private func isCurrentPairingHost(_ host: HostRecord) -> Bool {
        preferredPairingHost?.id == host.id && servers.isCurrentRemoteConnection(host)
    }

    /// The server a phone can pair with: the one the saved placement names,
    /// or the only other server this Mac is enrolled on. The credential is
    /// the one enrolled for that host and no other. The backend is the one
    /// this process keeps for that server, so a pairing window it opened
    /// survives this tab closing and can still be closed when it reopens.
    /// Only a server list that was read says which backends to drop; one
    /// that was not read leaves them all where they are.
    private func prepareServerPairing() async {
        await servers.load()
        guard !Task.isCancelled else { return }
        await ServerBridgePairingBackend.retainOnly(servers.enrolledServerIDs)
        guard !Task.isCancelled else { return }
        guard let server = preferredPairingHost else {
            serverPairing = nil
            return
        }
        guard isCurrentPairingHost(server) else { return }
        let credential = await servers.credential(for: server)
        guard let backend = await ServerBridgePairingBackend.sharedIfCurrent(
            host: server, credential: credential, isCurrent: { isCurrentPairingHost(server) }
        ), !Task.isCancelled, isCurrentPairingHost(server) else { return }
        serverPairing = ServerPairingTarget(host: server, backend: backend)
    }

    private var pairingCard: some View {
        GroupBox("Pairing Code and QR") {
            VStack(alignment: .leading, spacing: 12) {
                if let window, inviteURL != nil {
                    if let qr = renderedQR {
                        Image(nsImage: qr)
                            .resizable()
                            .interpolation(.none)
                            .frame(width: 180, height: 180)
                            .accessibilityLabel("Pairing Code QR")
                    }
                    Text(PhoneSettingsDisplay.groupedCode(window.code))
                        .font(.system(size: 32, weight: .semibold, design: .monospaced))
                    Text("Expires \(window.expiresAt, format: Date.FormatStyle(date: .omitted, time: .shortened)) · \(window.attemptsRemaining) attempts left")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button("Close Code") {
                        Task {
                            await session.closePhonePairingWindow()
                            await reload()
                        }
                    }
                    .help("Invalidate this code so it cannot be used to pair another phone.")
                } else {
                    Button("Show Pairing Code and QR") {
                        Task {
                            errorMessage = nil
                            if await session.openPhonePairingWindow() == nil {
                                errorMessage = "Could not open a pairing window.\u{00A0} Make sure the listener is on."
                            }
                            await reload()
                        }
                    }
                    .help("Show a temporary code and scannable QR to pair an iPhone with this Mac.")
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var devicesCard: some View {
        GroupBox("Paired Phones") {
            VStack(alignment: .leading, spacing: 8) {
                if devices.isEmpty {
                    Text("No phones paired.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(devices) { device in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(device.name).font(.body)
                                Text("Added \(phoneDate(device.createdAt))")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button("Revoke") {
                                Task {
                                    if await session.revokePairedPhone(id: device.id) {
                                        await reload()
                                    } else {
                                        errorMessage = "Could not revoke \(device.name). Try again."
                                    }
                                }
                            }
                            .help("Disconnect \(device.name) from this Mac and require pairing again.")
                        }
                        Divider()
                    }
                }
                Button("Refresh") {
                    Task { await reload() }
                }
                .help("Reload paired phones, the current code, and available routes on this Mac.")
                .font(.caption)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var routesCard: some View {
        GroupBox("Phone Pairing Addresses") {
            VStack(alignment: .leading, spacing: 8) {
                if routes.isEmpty {
                    Text(serverName.isEmpty ? "No routes advertised yet." : "\(serverName) advertises no routes yet.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Text("Routes appear here once the companion advertises them.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    ForEach(routes) { route in
                        PairingEndpointRow(route: route, hostName: "This Mac")
                        Divider()
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func reload() async {
        errorMessage = nil
        let snapshot = await session.loadPhoneSnapshot()
        devices = snapshot.devices
        window = snapshot.window
        inviteURL = snapshot.inviteURL
        serverName = snapshot.serverName
        routes = snapshot.routes
        if let inviteURL {
            let key = inviteURL.absoluteString
            if renderedQRKey != key {
                // Drop the old code at once: the new window's invite must
                // never show the previous window's QR while it renders.
                renderedQR = nil
                let image = await Task.detached(priority: .userInitiated) {
                    Self.makeQRImage(from: key)
                }.value
                guard self.inviteURL?.absoluteString == key else { return }
                if let image {
                    // The key is set only on success, so a failed render
                    // stays retryable: Refresh re-renders instead of
                    // serving the cached failure forever.
                    renderedQRKey = key
                    renderedQR = image
                } else {
                    renderedQRKey = nil
                    renderedQR = nil
                    errorMessage = "Could not draw the pairing code.\u{00A0} Select Refresh to try again."
                }
            }
        } else {
            renderedQRKey = nil
            renderedQR = nil
        }
    }

    private func phoneDate(_ seconds: Double) -> String {
        Self.phoneDateString(seconds)
    }

    static func phoneDateString(_ seconds: Double) -> String {
        Date(timeIntervalSince1970: seconds).formatted(date: .abbreviated, time: .omitted)
    }

    /// Renders off the main thread: reload() awaits this in a detached
    /// task and assigns the result back on the MainActor, so pairing-window
    /// fetches, toggles, and Refresh never stall interaction. The context
    /// is created per render because the shared one lives on the MainActor;
    /// renders happen once per pairing window, so setup cost is negligible.
    nonisolated static func makeQRImage(from string: String) -> NSImage? {
        #if canImport(CoreImage.CIFilterBuiltins)
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: 180, height: 180))
        #else
        return nil
        #endif
    }
}

/// The server's half of the Phone tab (BF-2713): what `MacPhoneSettings`
/// shows for this Mac, answered by the server's companion bridge. It owns
/// its own snapshot because the server's window and devices live there and
/// not in `MacSession`; like the Mac's cards it renders a credential only
/// while its window is open.
private struct ServerPairingCard: View {
    let backend: ServerBridgePairingBackend
    let title: String

    @State private var snapshot = PhoneSettingsSnapshot()
    @State private var errorMessage: String?
    @State private var renderedQR: NSImage? = nil
    @State private var renderedQRKey: String? = nil

    var body: some View {
        GroupBox("Pair With \(title.isEmpty ? "The Server" : title)") {
            VStack(alignment: .leading, spacing: 12) {
                Text("A phone paired here syncs with this server.\u{00A0} Use the phone pairing addresses below when entering an address on your iPhone.")
                    .font(.caption)
                    .foregroundColor(.secondary)

                if let window = snapshot.window, snapshot.inviteURL != nil {
                    if let qr = renderedQR {
                        Image(nsImage: qr)
                            .resizable()
                            .interpolation(.none)
                            .frame(width: 180, height: 180)
                            .accessibilityLabel("Server Pairing Code QR")
                    }
                    Text(PhoneSettingsDisplay.groupedCode(window.code))
                        .font(.system(size: 32, weight: .semibold, design: .monospaced))
                    Text("Expires \(window.expiresAt, format: Date.FormatStyle(date: .omitted, time: .shortened)) · \(window.attemptsRemaining) attempts left")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Button("Close Code") {
                        Task {
                            await backend.closePairingWindow()
                            // The code stays on screen when the server did not
                            // confirm the close, so the reason is what the tab shows.
                            errorMessage = await backend.lastError?.errorDescription
                            await reload()
                        }
                    }
                    .help("Invalidate this server’s pairing code.")
                } else {
                    Button("Show Server Pairing Code and QR") {
                        Task {
                            if await backend.openPairingWindow() == nil {
                                errorMessage = (await backend.lastError)?.errorDescription
                                    ?? "Could not open a pairing window on the server.\u{00A0} Try again."
                            }
                            await reload()
                        }
                    }
                    .help("Show a temporary code and scannable QR to pair an iPhone with this server.")
                }

                Divider()
                Text(snapshot.devices.isEmpty ? "No phones paired with the server." : "Phones Paired With The Server")
                    .font(.caption)
                    .foregroundColor(.secondary)
                ForEach(snapshot.devices) { device in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(device.name).font(.body)
                            Text("Added \(MacPhoneSettings.phoneDateString(device.createdAt))")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("Revoke") {
                            Task {
                                if await backend.revokeDevice(id: device.id) {
                                    await reload()
                                } else {
                                    errorMessage = (await backend.lastError)?.errorDescription
                                        ?? "Could not revoke \(device.name). Try again."
                                }
                            }
                        }
                        .help("Disconnect \(device.name) from this server and require pairing again.")
                    }
                    Divider()
                }

                Text(snapshot.routes.isEmpty
                     ? (snapshot.serverName.isEmpty ? "No routes advertised yet." : "\(snapshot.serverName) advertises no routes yet.")
                     : "Phone Pairing Addresses")
                    .font(.caption)
                    .foregroundColor(.secondary)
                ForEach(snapshot.routes) { route in
                    PairingEndpointRow(route: route, hostName: title.isEmpty ? "The Server" : title)
                    Divider()
                }

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption)
                        .foregroundColor(.red)
                }
                Button("Refresh") {
                    Task { await reload() }
                }
                .help("Reload the server’s paired phones, current code, and available routes.")
                .font(.caption)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await reload() }
    }

    private func reload() async {
        snapshot = await PhoneSettingsSnapshotLoader(backend: backend).loadConsistent()
        if let inviteURL = snapshot.inviteURL {
            let key = inviteURL.absoluteString
            if renderedQRKey != key {
                // The same rule as the Mac's card: the previous window's QR
                // leaves before the new one's is drawn.
                renderedQR = nil
                let image = await Task.detached(priority: .userInitiated) {
                    MacPhoneSettings.makeQRImage(from: key)
                }.value
                guard snapshot.inviteURL?.absoluteString == key else { return }
                if let image {
                    renderedQRKey = key
                    renderedQR = image
                } else {
                    renderedQRKey = nil
                    renderedQR = nil
                    errorMessage = "Could not draw the pairing code.\u{00A0} Select Refresh to try again."
                }
            }
        } else {
            renderedQRKey = nil
            renderedQR = nil
        }
    }
}

private struct PairingEndpointRow: View {
    var route: PhoneRouteRow
    var hostName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(route.endpoint?.url ?? route.url)
                    .font(.body)
                    .textSelection(.enabled)
                Spacer()
                Label(route.kindLabel, systemImage: route.protected ? "lock.fill" : "house")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let endpoint = route.endpoint {
                Text("Port \(endpoint.port, format: .number.grouping(.never))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Copy URL") { copy(endpoint.url) }
                        .accessibilityLabel("Copy \(route.kindLabel) pairing URL for \(hostName)")
                        .help("Copy this phone pairing address.")
                    Button("Copy Port") { copy(String(endpoint.port)) }
                        .accessibilityLabel("Copy \(route.kindLabel) pairing port for \(hostName)")
                        .help("Copy the port for this phone pairing address.")
                }
            }
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }
}
