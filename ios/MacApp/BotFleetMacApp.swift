import SwiftUI
import AppKit
import UserNotifications
import CompanionCore

/// Application delegate for the native macOS desktop app.
///
/// The quit-time shutdown has to finish before the process exits, so the
/// delegate answers `applicationShouldTerminate(_:)` with `.terminateLater` and
/// only replies once the async shutdown is done.  AppKit terminates the process
/// as soon as `willTerminateNotification` is delivered, so a detached `Task`
/// in a notification handler is abandoned before the shutdown request ever
/// reaches the harness.
@MainActor
final class BotFleetMacAppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    /// The session that owns the lifecycle policy.  Weak, because the session
    /// outlives neither the delegate nor the app, and the delegate must not
    /// keep it alive across a termination.
    weak var session: MacSession? {
        didSet {
            guard let session, let pendingNotification else { return }
            self.pendingNotification = nil
            session.openMacNotification(pendingNotification)
        }
    }
    private var pendingNotification: MacNotificationResponse?

    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        MacNotificationCenter.registerCategories()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard let action = MacNotificationResponse(
            actionIdentifier: response.actionIdentifier, userInfo: response.notification.request.content.userInfo
        ) else { return }
        await handleNotificationResponse(action)
    }

    private func handleNotificationResponse(_ action: MacNotificationResponse) {
        if let session { session.openMacNotification(action) }
        else { pendingNotification = action }
    }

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
            MacFindConversationCommands()

            //  The File menu's New Window never made sense for one window.
            //  The group is what the window can create and save, plus the
            //  folder where the app keeps its data (BF-2729).
            CommandGroup(replacing: .newItem) {
                Button("New Bot…", action: session.presentNewBot)
                    .keyboardShortcut("n", modifiers: [.command])
                    .disabled(session.isCreatingBot || !session.canManageBots)
                    .help(session.status.isConnected ? "Open the form to name a new bot" : "Connect to a fleet to create a bot")
                Button("New Thread…") {
                    Task { await session.createThreadOnActiveBot() }
                }
                .keyboardShortcut("t", modifiers: [.command])
                .disabled(!session.canCreateThreadOnActiveBot)
                .help("Start a separate conversation with the selected bot")
                Button("New Room…") {
                    session.isPresentingNewRoom = true
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(!session.canCreateRoom)
                .help(session.canCreateRoom
                    ? "Make a room from the bots on the host in the window."
                    : "Connect to This Mac or a BotFleet Server to create a room.")
                Divider()
                Button("Export Bots…") {
                    Task { await session.exportBots() }
                }
                .disabled(!session.canExportPlaybook)
                .help("Save the fleet’s bot playbook as a file")
                Button("Import Bots…") { session.presentTeamImport() }
                    .disabled(!session.canImportBots)
                    .help("Import A Playbook Or Scout A Folder On A Connected BotFleet Server.")
                Menu("Save This Conversation") {
                    Button("Markdown…") { session.saveThisConversation(.markdown) }
                    Button("JSON…") { session.saveThisConversation(.json) }
                }
                .disabled(!session.canSaveThisConversation)
                .help("Save the selected conversation or room as a file")
                Button("Export All Conversations…") {
                    Task { await session.exportAllConversations() }
                }
                .disabled(!session.canExportFiles)
                .help("Save the fleet’s conversations as a file")
                Button("Chat Files…") {
                    session.isPresentingChatFiles = true
                }
                .disabled(session.chatFileConnection == nil || session.fleetSearchPresentation != nil)
                .help("Find attachments in bot conversations")
                Divider()
                Button("Open Data Folder") {
                    session.openDataFolder()
                }
                .help("Show BotFleet’s local data in Finder")
            }

            CommandMenu("Bot") {
                Button("Review Conversation for Skills…", action: session.presentSkillReview)
                    .disabled(!session.canReviewConversationSkills)
                    .help("Open /refine for the current conversation")
                Divider()
                Button("Bot Settings…") {
                    if let bot = session.activeBot { session.presentBotSettings(bot) }
                }
                .disabled(session.activeBot == nil || !session.canManageBots)
                .help("Edit the selected bot’s profile and notifications")
                Button("Delete Bot…", role: .destructive) {
                    if let bot = session.activeBot { session.confirmDeleteBot(bot) }
                }
                .disabled(session.activeBot == nil || !session.canManageBots)
                .help("Review the permanent deletion of the selected bot")
            }

            CommandGroup(after: .help) {
                Button("BotFleet Documentation") {
                    session.openDocumentation()
                }
                .help("Open the BotFleet documentation in your browser")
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
                .help("Show the installed version of BotFleet")
            }

            CommandMenu("Fleet") {
                MacFleetSearchCommand()
                Divider()
                Button("Reconnect") {
                    session.reconnect()
                }
                .keyboardShortcut("r", modifiers: [.command])
                .help("Refresh the connection to the fleet shown in this window")

                //  The window lists the fleet's routines here (BF-2769).  A
                //  routine is a schedule the harness keeps, so the row is off
                //  where there is no harness to ask.
                Button("Routines…") {
                    session.presentRoutines()
                }
                .disabled(!session.canManageRoutines)
                .help(session.canManageRoutines
                    ? "List, make and change this fleet's routines"
                    : "Connect to a BotFleet Server to manage routines.")

                //  The window lists the fleet's resource triggers here.  A
                //  trigger watches this computer and starts a bot's work,
                //  so the row is off where there is no harness to ask.
                Button("Resource Triggers…") {
                    session.presentResourceTriggers()
                }
                .disabled(!session.canManageResourceTriggers)
                .help(session.canManageResourceTriggers
                    ? "List, make and change this fleet's resource triggers"
                    : "Connect to a BotFleet Server to manage resource triggers.")

                //  The window lists the fleet's webhooks here.  A webhook
                //  receives another tool's events and starts a bot's work,
                //  so the row is off where there is no harness to ask.
                Button("Webhooks…") {
                    session.presentWebhooks()
                }
                .disabled(!session.canManageWebhooks)
                .help(session.canManageWebhooks
                    ? "List and change this fleet's webhooks"
                    : "Connect to a BotFleet Server to manage webhooks.")

                //  The window shows one host at a time (BF-2721).  This is the
                //  way back from a server, and the menu under it moves the
                //  window to another tested server without a trip through
                //  Settings › Servers, where a server is tested.
                if session.shownHost.isServer {
                    Button("Show This Mac In The Window") { session.connect() }
                        .help("Open this Mac’s local fleet")
                }
                let switchableServers = MacWindowRoute.switchableServers(in: session.servers.hosts)
                if !switchableServers.isEmpty {
                    Menu("Show A Server In The Window") {
                        ForEach(switchableServers) { host in
                            Button(MacWindowRoute.menuLabel(host, in: session.servers.hosts)) {
                                session.connect(host: host)
                            }
                            .disabled(session.shownHost.shows(host))
                            .help("Show this server’s fleet in the window")
                        }
                    }
                    .help("Choose a server’s fleet to display in this window")
                }

                let stopTarget = session.composerStopTarget
                Button("Stop Active Turn") {
                    guard let stopTarget else { return }
                    Task { await session.stopActiveTurn(in: stopTarget) }
                }
                .keyboardShortcut(".", modifiers: [.command])
                .disabled(!session.canStopActiveTurn)
                .help("Cancel the current turn in the displayed conversation")

                Divider()

                Button("Stop Desktop Control (Emergency Stop)") {
                    session.triggerCuaEmergencyStop()
                }
                .keyboardShortcut(.escape, modifiers: [.command, .shift])
                .help("Immediately stop BotFleet’s desktop control")

                Button("Shut Down Server & Local VM") {
                    Task { await session.shutDownServerAndLocalVM() }
                }
                .disabled(session.isShuttingDownServer || session.shownHost.isServer)
                .help(session.shownHost.isServer
                      ? "The server controls answer only to the harness on this Mac."
                      : "Shut down the BotFleet Server and Local VM on this Mac.")

                Button(MacWindowRoute.loopbackVmCommandTitle("Start Shared VM")) {
                    Task { await session.startSharedVM() }
                }
                .disabled(!(session.controlStatus?.canStartSharedVM ?? false) || session.isControllingVM)
                .help("Start the shared Local VM")

                Button(MacWindowRoute.loopbackVmCommandTitle("Restart Shared VM")) {
                    Task { await session.restartSharedVM() }
                }
                .disabled(!(session.controlStatus?.canRestartSharedVM ?? false) || session.isControllingVM)
                .help("Recreate and restart the shared Local VM")

                Button(MacWindowRoute.loopbackVmCommandTitle("Stop Local VMs")) {
                    Task { await session.stopLocalVMs() }
                }
                //  The stop route stops every VM the harness manages, so the
                //  row is gated on any of them running, not on the shared one.
                .disabled((session.controlStatus?.runningVMCount ?? 0) == 0 || session.isControllingVM)
                .help("Stop the Local VMs managed by BotFleet")

                Button(MacWindowRoute.loopbackVmCommandTitle("Start Remote VM")) {
                    Task { await session.startSharedRemoteVM() }
                }
                .disabled(!(session.controlStatus?.canStartSharedRemoteVM ?? false) || session.isControllingVM)
                .help("Start the shared Remote / Cloud VM")

                Button(MacWindowRoute.loopbackVmCommandTitle("Restart Remote VM")) {
                    Task { await session.restartSharedRemoteVM() }
                }
                .disabled(!(session.controlStatus?.canRestartSharedRemoteVM ?? false) || session.isControllingVM)
                .help("Restart the shared Remote / Cloud VM")

                Button(MacWindowRoute.loopbackVmCommandTitle("Stop Remote VMs")) {
                    Task { await session.stopRemoteVMs() }
                }
                .disabled((session.controlStatus?.runningRemoteVMCount ?? 0) == 0 || session.isControllingVM)
                .help("Stop the Remote / Cloud VMs managed by BotFleet")

                //  The installed harness is started through launchd on request
                //  (BF-2700).  The sentence that says why this row is greyed
                //  out lives in Settings › Lifecycle, which always shows it.
                Button("Start BotFleet on This Mac") {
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
                        .help("Open \(section.displayTitle) settings")
                    }
                }
                .help("Open a section of BotFleet settings")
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
                                        "Allow iOS Mac App Launch",
                                        isOn: Binding(
                                            get: { session.lifecycleSettings.allowRemoteDesktopLaunch ?? false },
                                            set: { newValue in
                                                var updated = session.lifecycleSettings
                                                updated.allowRemoteDesktopLaunch = newValue
                                                Task { await session.saveLifecycleSettings(updated) }
                                            }
                                        )
                                    )
                                    .help("Let the paired iPhone start BotFleet on this Mac")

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
                                    .help("Keep the local server available when the BotFleet window closes")

                                    Toggle(
                                        "Host The Companion API From This App",
                                        isOn: Binding(
                                            get: { session.companionListenerEnabled },
                                            set: { newValue in
                                                Task { await session.setCompanionListenerEnabled(newValue) }
                                            }
                                        )
                                    )
                                    .help("Let paired devices connect to the native app on this Mac")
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
                                        .help("Shut down BotFleet Server and its Local VM on this Mac")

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

                            GroupBox("Appearance") {
                                VStack(alignment: .leading, spacing: 12) {
                                    MacChatTextSizeSetting()
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }

                            GroupBox("Diagnostics") {
                                HStack {
                                    Button("Export Redacted Diagnostics Report…") {
                                        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
                                            ?? FileManager.default.temporaryDirectory
                                        let dest = desktop.appendingPathComponent(DiagnosticsReporter.diagnosticsFileName())
                                        _ = try? session.exportDiagnosticsReport(to: dest)
                                    }
                                    Spacer()
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }

                            GroupBox("Bot List") {
                                VStack(alignment: .leading, spacing: 12) {
                                    Picker("Sort Bots", selection: Binding(
                                        get: { session.botListSortMode },
                                        set: { newMode in
                                            session.withCurrentSidebar { await $0.saveBotListSortMode(newMode) }
                                        }
                                    )) {
                                        ForEach(BotListSortMode.allCases, id: \.rawValue) { mode in
                                            Text(mode.displayTitle).tag(mode)
                                        }
                                    }
                                    Text("Manual Order lets you drag bots into place.\u{00A0} Most Recent Message puts the last active bot first.\u{00A0} This Mac saves its own order.\u{00A0} A paired server shares its order with the phone.")
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }

                            GroupBox("Composer") {
                                VStack(alignment: .leading, spacing: 12) {
                                    MacComposerReturnKeySetting()
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        } else if section == .servers {
                            MacServersSettings(
                                coordinator: session.servers,
                                shown: session.shownHost,
                                onLocalSaved: session.localAddressSaved,
                                onShow: { session.connect(host: $0) }
                            )
                        } else if section == .lifecycle {
                            MacLifecycleSettingsView(session: session)
                        } else if section == .resources {
                            MacResourcesSettings(coordinator: session.resources)
                        } else if section == .secrets {
                            MacSecretsSettings(servers: session.servers)
                        } else if section == .models {
                            MacModelsSettingsView(session: session)
                        } else if section == .voice {
                            MacVoiceSettingsView(session: session)
                        } else if section == .shortcuts {
                            MacShortcutsSettingsView(session: session)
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
