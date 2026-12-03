import SwiftUI
import AppKit
import CompanionCore

/// Application delegate for the native macOS desktop app.
///
/// The quit-time shutdown has to finish before the process exits, so the
/// delegate answers `applicationShouldTerminate(_:)` with `.terminateLater` and
/// only replies once the async shutdown is done.  AppKit terminates the process
/// as soon as `willTerminateNotification` is delivered, so a detached `Task`
/// in a notification handler is abandoned before the shutdown request ever
/// reaches the harness.
final class BotFleetMacAppDelegate: NSObject, NSApplicationDelegate {
    /// The session that owns the lifecycle policy.  Weak, because the session
    /// outlives neither the delegate nor the app, and the delegate must not
    /// keep it alive across a termination.
    weak var session: MacSession?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let session else { return .terminateNow }
        Task { @MainActor in
            await session.handleAppTermination()
            NSApplication.shared.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

/// Captures the `NSWindow` that hosts a SwiftUI scene.
///
/// The window-close policy has to be evaluated for the app's main window only,
/// so the observer is bound to that window instance instead of to every
/// `NSWindow` (closing the Settings panel must not stop the harness).
private final class WindowCaptureView: NSView {
    var onWindow: ((NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        onWindow?(window)
    }
}

private struct WindowAccessor: NSViewRepresentable {
    let onWindow: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = WindowCaptureView()
        view.onWindow = onWindow
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

@main
struct BotFleetMacApp: App {
    @StateObject private var session = MacSession()
    @NSApplicationDelegateAdaptor(BotFleetMacAppDelegate.self) private var appDelegate
    /// One updater for the app lifetime (BF-2628).  The service starts once,
    /// below, and Sparkle owns scheduling, verification and installation.
    private let updater: NativeMacUpdater

    @MainActor
    init() {
        // Sentry first, so a crash in session startup is captured; it stays
        // inert without a stamped DSN (BF-2541).  Notifications are NEVER
        // requested at launch.
        MacSentryTelemetry.start()
        updater = NativeMacUpdater()
        // The service start is fail-soft:  without a configured feed the app
        // simply reports updates unavailable (BF-2628).  Invoked exactly once.
        updater.service.start()
    }

    var body: some Scene {
        WindowGroup {
            MacRootView()
                .environmentObject(session)
                .frame(minWidth: 860, minHeight: 560)
                .background(WindowAccessor { window in
                    session.registerMainWindow(window)
                })
                .onAppear {
                    #if os(macOS)
                    // Every menubar row needs a handler, or the surface this
                    // PR ships is a menu of dead buttons.
                    session.menubarController.onOpenBotFleet = {
                        session.activateMainWindow()
                    }
                    session.menubarController.onComposeNewMessage = {
                        session.focusComposer()
                    }
                    session.menubarController.onDictateMessage = {
                        session.beginMenubarDictation()
                    }
                    session.menubarController.onSelectWaitingBot = { item in
                        session.selectWaitingBot(item)
                    }
                    session.menubarController.onTogglePauseResumeAll = {
                        session.togglePauseResumeAll()
                    }
                    session.menubarController.onOpenSettings = {
                        session.openSettings()
                    }
                    session.menubarController.installIfNeeded()
                    #endif
                    appDelegate.session = session
                    session.launch()
                }
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1120, height: 760)
        .commands {
            SidebarCommands()
            NativeUpdatesCommands(service: updater.service)

            //  The File menu's New Window never made sense for one window.
            //  The group is what the window can start and save:  the action
            //  the sidebar's add button runs, a new conversation on the
            //  selected bot, a new room, the two exports, and the folder this
            //  app keeps its data in (BF-2729).  Close Window is the menu's
            //  own and stays.
            CommandGroup(replacing: .newItem) {
                Button("New Bot…") {
                    Task { @MainActor in await session.createBot() }
                }
                .keyboardShortcut("n", modifiers: [.command])
                .disabled(session.isCreatingBot || !session.status.isConnected)
                Button("New Thread…") {
                    Task { await session.createThreadOnActiveBot() }
                }
                .keyboardShortcut("t", modifiers: [.command])
                .disabled(!session.canCreateThreadOnActiveBot)
                Button("New Room…") {
                    session.isPresentingNewRoom = true
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!session.canCreateRoom)
                .help(session.canCreateRoom
                    ? "Make a room from the bots on the host in the window."
                    : "Rooms are made by the BotFleet Server, which is not answering.")
                Divider()
                Button("Export Bots…") {
                    Task { await session.exportBots() }
                }
                .disabled(!session.canExportPlaybook)
                Button("Import Bots…") { session.presentTeamImport() }
                    .disabled(!session.canImportBots)
                    .help("Import A Playbook Or Scout A Folder On A Connected BotFleet Server.")
                Button("Export All Conversations…") {
                    Task { await session.exportAllConversations() }
                }
                .disabled(!session.canExportFiles)
                Divider()
                Button("Open Data Folder") {
                    session.openDataFolder()
                }
            }

            CommandGroup(after: .help) {
                Button("BotFleet Documentation") {
                    session.openDocumentation()
                }
            }

            CommandGroup(replacing: .appInfo) {
                Button("About BotFleet") {
                    NSApplication.shared.orderFrontStandardAboutPanel(
                        options: [
                            NSApplication.AboutPanelOptionKey.applicationName: "BotFleet",
                            NSApplication.AboutPanelOptionKey.version: session.capabilities.versionStamp,
                        ]
                    )
                }
            }

            CommandMenu("Fleet") {
                Button("Reconnect") {
                    session.reconnect()
                }
                .keyboardShortcut("r", modifiers: [.command])

                //  The window shows one host at a time (BF-2721).  This is the
                //  way back from a server, and the menu under it moves the
                //  window to another tested server without a trip through
                //  Settings › Servers, where a server is tested.
                if session.shownHost.isServer {
                    Button("Show This Mac In The Window") { session.connect() }
                }
                let switchableServers = MacWindowRoute.switchableServers(in: session.servers.hosts)
                if !switchableServers.isEmpty {
                    Menu("Show A Server In The Window") {
                        ForEach(switchableServers) { host in
                            Button(MacWindowRoute.menuLabel(host, in: session.servers.hosts)) {
                                session.connect(host: host)
                            }
                            .disabled(session.shownHost.shows(host))
                        }
                    }
                }

                Button("Stop Active Turn") {
                    guard let target = session.composerStopTarget else { return }
                    Task { await session.stopActiveTurn(in: target) }
                }
                .keyboardShortcut(".", modifiers: [.command])
                .disabled(!session.canStopActiveTurn)

                Divider()

                Button("Stop Desktop Control (Emergency Stop)") {
                    session.triggerCuaEmergencyStop()
                }
                .keyboardShortcut(.escape, modifiers: [.command, .shift])

                Button("Shut Down Server & Local VM") {
                    Task { await session.shutDownServerAndLocalVM() }
                }
                .disabled(session.isShuttingDownServer || session.shownHost.isServer)
                .help(session.shownHost.isServer
                      ? "The server controls answer only to the harness on this Mac."
                      : "Shut down the BotFleet Server and Local VM on this Mac.")

                Button("Start Shared VM") {
                    Task { await session.startSharedVM() }
                }
                .disabled(!(session.controlStatus?.canStartSharedVM ?? false) || session.isControllingVM)

                Button("Stop Local VMs") {
                    Task { await session.stopLocalVMs() }
                }
                //  The stop route stops every VM the harness manages, so the
                //  row is gated on any of them running, not on the shared one.
                .disabled((session.controlStatus?.runningVMCount ?? 0) == 0 || session.isControllingVM)

                //  The installed harness is started through launchd on request
                //  (BF-2700).  The sentence that says why this row is greyed
                //  out lives in Settings › Lifecycle, which always shows it.
                Button("Start Server") {
                    Task { await session.startServer() }
                }
                .disabled(session.startServerRefusal != nil)
                .help(session.startServerRefusal ?? "Start the installed BotFleet Server.")

                Divider()

                Menu("Settings Section") {
                    ForEach(MacSettingsSection.allCases) { section in
                        Button(section.displayTitle) {
                            session.activeSettingsSection = section
                            //  Picking the section is not enough:  the
                            //  Settings window has to open, or the item does
                            //  nothing.
                            session.presentSettingsScene()
                        }
                    }
                }
            }
        }

        #if os(macOS)
        Settings {
            TabView(selection: $session.activeSettingsSection) {
                ForEach(MacSettingsSection.allCases) { section in
                    VStack(alignment: .leading, spacing: 16) {
                        Text(section.displayTitle)
                            .font(.headline)

                        if section == .general {
                            GroupBox("Remote Wake & Lifecycle") {
                                VStack(alignment: .leading, spacing: 12) {
                                    Toggle(
                                        "Allow iOS Remote Desktop Launch",
                                        isOn: Binding(
                                            get: { session.lifecycleSettings.allowRemoteDesktopLaunch ?? false },
                                            set: { newValue in
                                                var updated = session.lifecycleSettings
                                                updated.allowRemoteDesktopLaunch = newValue
                                                Task { await session.saveLifecycleSettings(updated) }
                                            }
                                        )
                                    )

                                    Toggle(
                                        "Keep Server Running When Window Closes",
                                        isOn: Binding(
                                            get: { session.lifecycleSettings.persistOnExit },
                                            set: { newValue in
                                                var updated = session.lifecycleSettings
                                                updated.persistOnExit = newValue
                                                Task { await session.saveLifecycleSettings(updated) }
                                            }
                                        )
                                    )

                                    Toggle(
                                        "Host The Companion API From This App",
                                        isOn: Binding(
                                            get: { session.companionListenerEnabled },
                                            set: { newValue in
                                                Task { await session.setCompanionListenerEnabled(newValue) }
                                            }
                                        )
                                    )
                                    Text(session.companionListenerState.summary)
                                        .font(.caption)
                                        .foregroundColor(.secondary)

                                    HStack {
                                        Button(role: .destructive) {
                                            Task { await session.shutDownServerAndLocalVM() }
                                        } label: {
                                            Text(session.isShuttingDownServer ? "Shutting Down…" : "Shut Down Server & Local VM")
                                        }
                                        .disabled(session.isShuttingDownServer || session.shownHost.isServer)

                                        Spacer()
                                    }
                                    .padding(.top, 4)

                                    if let errorMessage = session.lifecycleErrorMessage {
                                        Text(errorMessage)
                                            .font(.caption)
                                            .foregroundColor(.red)
                                    }
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        } else if section == .servers {
                            MacServersSettings(
                                coordinator: session.servers,
                                shown: session.shownHost,
                                onLocalSaved: { session.connect(host: $0) },
                                onShow: { session.connect(host: $0) }
                            )
                        } else if section == .lifecycle {
                            MacLifecycleSettingsView(session: session)
                        } else if section == .resources {
                            MacResourcesSettings(coordinator: session.resources)
                        } else if section == .secrets {
                            MacSecretsSettings(servers: session.servers)
                        } else if section == .permissions,
                                  let banner = session.notificationCoordinator.settingsStatusBanner {
                            Text(banner)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        } else if section == .phone {
                            MacPhoneSettings(session: session)
                        } else if section.isImplemented {
                            Text(session.capabilities.versionStamp)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            //  A section with no screen behind it says so.
                            //  The version stamp stood in for the screen and
                            //  read like one.
                            Text(section.unavailableCopy)
                                .font(.callout)
                                .foregroundColor(.secondary)
                        }

                        Spacer()
                    }
                    .padding(24)
                    .tabItem {
                        Label(section.displayTitle, systemImage: section.symbolName)
                    }
                    .tag(section)
                }
            }
            .frame(width: 620, height: 500)
        }
        #endif
    }
}
