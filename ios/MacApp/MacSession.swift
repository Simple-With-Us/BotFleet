import Foundation
import SwiftUI
import AppKit
import CoreVideo
import Combine
import CompanionCore
#if os(macOS)
import AppKit
import UserNotifications
import UniformTypeIdentifiers
#endif

public enum MacConnectionStatus: Equatable, Sendable {
    case disconnected
    case connecting
    case connected(endpoint: String)
    case failed(String)

    public var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    public var statusPillKind: MacStatusPillKind {
        switch self {
        case .connected:
            return .connected
        case .connecting:
            return .reconnecting
        case .disconnected:
            return .offline
        case .failed:
            return .error
        }
    }

    public var statusColor: Color {
        switch statusPillKind {
        case .connected: return .green
        case .reconnecting: return .yellow
        case .offline: return .gray
        case .error: return .red
        }
    }

    public var displayText: String {
        switch self {
        case .connected(let endpoint): return "Connected (\(endpoint))"
        case .connecting: return "Connecting…"
        case .disconnected: return "Disconnected"
        case .failed(let msg): return "Error: \(msg)"
        }
    }
}

public typealias SidebarSelection = MacComposerDestination

@MainActor
public protocol MacSessionSourceProtocol: AnyObject {
    var state: CompanionState { get }
    var status: MacConnectionStatus { get }
    var selection: SidebarSelection? { get set }
    var selectedThreadId: String? { get set }
    var activeThreadId: String? { get }
    var activeTitle: String { get }
    var activeSubtitle: String { get }
    var activeMessages: [Message] { get }
    var activeStreamingText: String? { get }
    var activeReasoningText: String? { get }
    var unreadSummary: MacUnreadBadgeSummary { get }

    func connect(host: HostRecord)
    func disconnect()
    @discardableResult
    func sendMessage(_ text: String) async -> Bool
    func stopActiveTurn() async
}

struct MacRecordingEditChanged: Error {}

@MainActor
public final class MacSession: ObservableObject, MacSessionSourceProtocol {
    @Published public var state: CompanionState = CompanionState() {
        didSet {
            recordingTranscript = nil
            reconcileViewedThreadPick()
            reconcileComposerSelection()
            invalidateSkillReview()
            invalidateConversationSave()
        }
    }
    @Published public var status: MacConnectionStatus = .disconnected {
        didSet {
            invalidateSkillReview()
            invalidateConversationSave()
        }
    }
    @Published public var selection: SidebarSelection? {
        didSet {
            reconcileWaitingThreadPin()
            reconcileComposerSelection()
            invalidateSkillReview()
            invalidateConversationSave()
        }
    }
    @Published public var selectedThreadId: String? {
        didSet {
            reconcileComposerSelection()
            invalidateSkillReview()
            invalidateConversationSave()
        }
    }
    @Published private(set) var loadingOlderTranscripts: Set<String> = []
    @Published private(set) var olderTranscriptErrors: [String: String] = [:]
    @Published var isPresentingChatFiles = false
    @Published var fleetSearchPresentation: FleetSearchPresentation?
    @Published private var fleetSearchMatch: FleetSearchMatch?
    @Published private var transcriptCardReplies: [TranscriptCardReplyKey: TranscriptCardReplyState] = [:]
    private var historicalImageCache: [String: Data] = [:]
    @Published public var isSending: Bool = false
    @Published public private(set) var isCreatingBot = false
    @Published private var isDeletingBot = false
    @Published var botEditor: MacBotEditorTarget?
    @Published var botToDelete: MacBotDeletionTarget?
    /// Workspace busy-send default from `/api/config` (`"steer"` or `"queue"`).
    /// Unset workspaces default to `.steer` per the Dec 8, 2026 owner ruling (`BF-2444`).
    @Published public private(set) var busySendDefault: String?
    private var busySendConfigLoaded: Bool = false

    /// Effective busy-send mode for the native Mac composer.
    public var busySendMode: BusySendMode {
        BusySendPolicy.resolveMode(configured: busySendDefault)
    }

    /// The last fleet-action failure in the owner's words, shown in the
    /// sidebar.  Nil after any successful fleet action.
    @Published public var fleetActionErrorMessage: String? {
        didSet {
            // Another action ran, so what the last export said is history.
            if fleetActionNotice != nil { fleetActionNotice = nil }
        }
    }
    /// The last conversation-action failure in the owner's words, shown under
    /// the transcript.  Nil after any successful action.
    @Published public var conversationActionErrorMessage: String?
    // A draft can be edited and cleared while the original message is loading.
    private var composerDraftRevision = UUID()
    @Published private var composerDrafts = MacComposerDrafts() {
        didSet { composerDraftRevision = UUID() }
    }
    private var composerHost: MacComposerHost?
    private var previousComposerTarget: ComposerTarget?
    private(set) var composerNavigationRevision = UUID()
    @Published private(set) var nativeBackupSendError: String?
    @Published private(set) var newConversationError: String?
    private var newConversationRead: (
        id: UUID, check: MacNewConversationCommand.Check, task: Task<MacNewConversationCommand, Never>
    )?
    @Published private var checkedNewConversation: (
        check: MacNewConversationCommand.Check, result: MacNewConversationCommand
    )?
    private let nativeAttachmentStore: NativeMacChatAttachmentStore
    private let recordingImport: NativeLegacyStoreImport
    private var uncertainNativeAttachmentSends: [MacComposerDraftAddress: NativeAttachmentAttempt] = [:]
    @Published public private(set) var host: String = "127.0.0.1"
    @Published public private(set) var port: Int = 8799
    public let servers: ServersCoordinator
    public let resources: ResourcesCoordinator
    private var placementTelling = Set<AnyCancellable>()
    private var serversTelling = Set<AnyCancellable>()

    // Lifecycle & Remote Wake state (BF-2497)
    @Published public var lifecycleSettings = MacLifecycleSettings()
    @Published public var isShuttingDownServer = false
    /// The last lifecycle-save failure, so the Settings panel can say why the
    /// toggles went back to their previous values.
    @Published public var lifecycleErrorMessage: String?

    // Server status, Local VM controls and startup policy (BF-2688, Decision 1 Option C)
    /// What `GET /api/system/control` last answered.  `nil` until the first
    /// read lands, and left in place after a failed read so the section shows
    /// the last known state beside the reason the refresh failed.
    @Published public var controlStatus: MacControlStatus?
    /// Why the last status read or VM action failed.
    @Published public var controlStatusError: String?
    @Published public var isRefreshingControlStatus = false
    @Published public var isControllingVM = false
    /// What the last VM action did, so the button is not the only witness.
    @Published public var vmActionMessage: String?
    /// Live Local VM state from `GET /api/local-computer` on whichever host is currently shown.
    @Published public var localVmStatus: LocalVmStatus?
    @Published public var localVmError: String?
    @Published public var localVmActionMessage: String?
    @Published public var isRefreshingLocalVm = false
    @Published public var isControllingLocalVm = false
    /// Live Remote / Cloud VM (VPS) state from `GET /api/vps-computer` on whichever host is currently shown.
    @Published public var remoteVmStatus: RemoteVmStatus?
    @Published public var remoteVmError: String?
    @Published public var remoteVmActionMessage: String?
    @Published public var isRefreshingRemoteVm = false
    @Published public var isControllingRemoteVm = false
    /// The harness startup policy as the data directory's markers state it.
    @Published public var startupPolicy: MacServerLoginPolicy = .legacy
    /// Whether the installed wrapper honours the policy markers at all.  A
    /// wrapper from before the policy ignores them, and the toggle says so
    /// instead of writing files that change nothing.
    @Published public private(set) var supportsStartupPolicy = false
    /// Why the last startup-policy change failed.
    @Published public var startupPolicyErrorMessage: String?
    /// The startup-policy store for this Mac's data directory.
    public let startupPolicyStore: MacStartupPolicyStore
    /// What the last status read proved about whether the harness is up.
    ///
    /// The read's own outcome, never `controlStatus`:  a failed read keeps
    /// the last known status in place beside the reason, so the status alone
    /// would call a server that answered and has since stopped an answering
    /// one and hold the start control off for good.
    @Published public private(set) var controlPresence: MacServerPresence = .unknown
    /// The state of the installed LaunchAgent, as launchd last said it.
    @Published public private(set) var installedServerState: MacInstalledServerState?
    /// Whether a start is running, so the button waits with it instead of
    /// firing a second request the launchd fence would refuse anyway.
    @Published public private(set) var isStartingServer = false
    /// What the last start attempt did, or why the control is not offered.
    @Published public var serverStartMessage: String?
    /// The presence the last outcome was about.  An outcome is evidence about
    /// the state it was observed in; once the state moves, showing it would
    /// describe a server that is no longer there.
    @Published private var serverStartMessagePresence: MacServerPresence?

    // Native companion listener lifecycle (BF-2590, the lifecycle half of BF-2511)
    /// What the native companion listener is doing, mirrored from the
    /// controller so the Settings section observes it.
    @Published public var companionListenerState: CompanionListenerState = .off
    /// Whether the person turned the native companion listener on.  Off by
    /// default until the native pairing contract lands.
    @Published public var companionListenerEnabled: Bool = false
    /// Owns the listener's start and stop; the backend opens the app's store
    /// only on the first start, so nothing is created while the setting is off.
    public let companionListener: CompanionListenerController
    /// The concrete listener backend behind `companionListener`, kept so the
    /// Phone settings tab can open pairing windows and list devices without
    /// going through the controller's start/stop lifecycle.
    private let nativeListenerBackend: NativeCompanionListenerBackend

    // Native engine composition (sole-writer handoff from AG).  The
    // supervisor is owned here so its supervised-process count is readable
    // even before the listener first starts; the engine turns are read
    // through the listener-built runtime below.  Together they feed the
    // graceful-stop drain counters (AG busy-flag note).
    private let nativeProcessSupervisor: ProcessSupervisorActor
    private let nativeRuntimeBox: MacNativeRuntimeBox
    /// The one native runtime the listener and the chat window share
    /// (BF-2705).  It opens on first use by either, so nothing is created
    /// while neither is in use.
    private let nativeRuntimeHost: NativeMacRuntimeHost
    /// Native engine work currently in flight on the listener graph, for the
    /// server-bridge session state.  Zero until the listener first starts.
    @Published public private(set) var nativeBusy = MacNativeBusySnapshot()
    /// What the last quit-time native drain did, in the owner's words.
    @Published public private(set) var nativeDrainSummary: String?

    // CUA Live Stream & Safety state (BF-2499)
    @Published public var showCuaViewer: Bool = false
    @Published public var isCuaStreaming: Bool = false
    @Published public var cuaPixelBuffer: CVPixelBuffer?
    @Published public var cuaStatusMessage: String?
    @Published public var cuaRevocationBanner: String?

    // Phase 3: Voice, System Integration, Streaming Transcript & Settings Routing
    @Published public var voiceState: MacVoiceCaptureState = .idle
    @Published public var voiceRouteBanner: String?
    @Published var messagePlaybackSpeed = MessagePlaybackSpeed.load() {
        didSet { messagePlaybackSpeed.save() }
    }
    @Published public var activeSettingsSection: MacSettingsSection = .general
    @Published public var allBotsPaused: Bool = false
    /// Published model windows, keyed by instance and model.  Empty until a
    /// conversation asks for them.
    @Published public private(set) var modelWindows: [String: Int] = [:]
    /// instanceId to driver kind, from the same instance list as `modelWindows`.
    /// Empty until that list arrives, and never guessed from the instance id.
    @Published public private(set) var instanceDriverKinds: [String: String] = [:]
    /// The engines the harness offers, with the models each one has.
    /// Empty until that list arrives.
    @Published public private(set) var modelInstances: [Instance] = []
    @Published public private(set) var availableVoices: [Voice] = []
    @Published public private(set) var costTotals: CostLedgerTotals?
    @Published public private(set) var activeFaultBanners: [NativeFaultRecord] = []
    /// Bumped whenever something asks the composer to take the keyboard.
    @Published public var composerFocusToken: Int = 0

    public let voiceEngine = MacVoiceEngine()
    public let transcriptEngine = MacTranscriptEngine()
    public let hotkeyManager = MacGlobalHotkeyManager()
    public let notificationCoordinator = MacNotificationCoordinator()
    private var notificationPendingOpen = MacNotificationPendingOpen()
    private var connectedNotificationSource: MacNotificationSource?
    public let capabilities = MacDesktopCapabilities()
    #if os(macOS)
    public let menubarController = MacMenubarController()
    #endif

    private var client: CompanionClient?
    /// The harness client, when the window is talking to a harness that
    /// accepts writes.  The native engine and a disconnected window have
    /// none, so the per-message conversation actions stay off.
    var harnessClient: CompanionClient? {
        guard status.isConnected, !isNativeConnection, nativeChat == nil else { return nil }
        return client
    }

    var nativeReactionChat: NativeDesktopChat? {
        guard shownHost == .thisMac, status.isConnected, isNativeConnection else { return nil }
        return nativeChat
    }
    /// The chat window on the native engine, set while This Mac has no Node
    /// harness installed and the native store has been read (BF-2705).
    /// Messages go here instead of to `client` while it is set.
    private var nativeChat: NativeDesktopChat?
    private var nativeSendQueue: NativeMacSendQueue?
    @Published private var nativeQueueRows: [NativeMacQueuedSend] = []
    @Published private var nativeQueueReadFailed = false
    @Published private var nativeQueuedTurns: [Data: NativeMacQueuedSend] = [:]
    @Published private var nativeQueueActions: [NativeQueueRowTarget: NativeQueueAction] = [:]
    @Published private var nativeQueueError: (ComposerTarget, String)?
    private var nativeQueueReadID = UUID()
    private var nativeQueueAttempts: [MacComposerDraftAddress: NativeQueueAttempt] = [:]

    private struct NativeQueueAttempt {
        let id: UUID
        let submission: MacComposerSubmission
    }

    private struct NativeQueueRowTarget: Hashable {
        let conversation: ComposerTarget
        let row: Data

        init(_ entry: NativeMacQueuedSend, conversation: ComposerTarget) {
            self.conversation = conversation
            row = Data(entry.id.utf8)
        }
    }
    /// The store this Mac's own engine runs on, once the native connection
    /// has opened it (BF-2730).  The window reads it for the conversations
    /// export, which the native engine answers from its own store.
    private var nativeStore: DatabaseService?
    private let nativeSidebarPreferences: MacSidebarPreferencesStore
    /// Whether the current connection is the native one, from the moment it
    /// starts, so an installed-state read does not start it twice.
    private var isNativeConnection = false
    /// Which host the window shows (BF-2721): This Mac, or a server reached
    /// through the owner gate.  It stays put through a disconnect, so
    /// reconnecting knows what to come back to.
    @Published public private(set) var shownHost: MacWindowRoute = .thisMac
    /// True from launch until the startup route has been chosen.  The
    /// installed-state read at launch must not connect This Mac ahead of a
    /// server the applied placement names.
    private var launchRoutePending = false
    /// Native turns the window is reading, by thread, so Stop cancels the
    /// one in the open thread.  The id keeps a finished turn from removing
    /// a newer one on the same thread.
    private struct NativeTurn {
        let id: UUID
        let task: Task<Void, Never>
        let isRoom: Bool
        let questions: NativeMacPresetQuestions?

        func cancel() {
            questions?.invalidateWindowApprovals()
            task.cancel()
        }
    }

    @Published private var nativeTurns: [String: NativeTurn] = [:]
    @Published private var nativePresetCards: [String: NativePresetCard] = [:]
    private var streamTask: Task<Void, Never>?
    private var viewedThreadLoads: [String: Task<Void, Never>] = [:]
    private var connectionGeneration = UUID()
    private let avatarCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = 24 * 1024 * 1024
        return cache
    }()
    private var avatarCacheGeneration = UUID()
    private var avatarFetches: [String: (id: UUID, task: Task<Data?, Never>)] = [:]
    private var reconnectAttempt = 0
    private let policyStore: MacPersistencePolicyStore
    /// Starts the installed harness LaunchAgent on request (BF-2700).  Its
    /// boot-session reader is injected so the app reads the real boot and a
    /// test can supply its own.
    private let serverLaunchController: MacServerLaunchController
    private let permissionMonitor: CuaPermissionMonitor
    private let cuaStatusState = CuaStatusState()
    private var hasLaunched = false
    private var didDeliberatelyStopServer = false
    private weak var mainWindow: NSWindow?
    private var mainWindowObservers: [NSObjectProtocol] = []
    private var surfaceSyncThrottle = MacSystemSurfaceSyncThrottle()
    private var waitingThreadPin = MacWaitingThreadPin()
    private var pendingSystemSurfaceSync: Task<Void, Never>?
    private var notificationAuthorizationTask: Task<Bool, Never>?
    #if os(macOS)
    private var voiceCaptureCoordinator: MacVoiceCaptureCoordinator?
    private var settingsSceneOpener: (() -> Void)?
    #endif

    public init(
        policyStore: MacPersistencePolicyStore = MacPersistencePolicyStore(),
        startupPolicyStore: MacStartupPolicyStore = MacStartupPolicyStore(),
        serverLaunchController: MacServerLaunchController? = nil,
        permissionMonitor: CuaPermissionMonitor = CuaPermissionMonitor()
    ) {
        self.policyStore = policyStore
        self.startupPolicyStore = startupPolicyStore
        self.serverLaunchController = serverLaunchController ?? MacServerLaunchController(
            store: startupPolicyStore,
            bootSession: { try startupPolicyStore.readBootSession() }
        )
        let hostStore = HostStore(fileURL: policyStore.dataDir.appendingPathComponent("hosts.json"))
        self.servers = ServersCoordinator(store: hostStore, hostContacts: HostContactHistory(defaults: .standard))
        self.resources = ResourcesCoordinator(store: hostStore)
        self.resources.observeHosts(from: self.servers)
        self.permissionMonitor = permissionMonitor
        if let localPersist = policyStore.readPersistOnExit() {
            self.lifecycleSettings = MacLifecycleSettings(
                allowRemoteDesktopLaunch: nil,
                persistOnExit: localPersist
            )
        }
        // BF-2511's acceptance has landed: durable device credentials
        // (digest-only `devices.json`, revocation, the fleet cap), Origin
        // rejection on every device route, and the pairing contract now
        // stand between a network peer and this listener.  So the LAN
        // opt-in and the Bonjour advertisement turn on together here —
        // and only together: both read the one explicit opt-in
        // (`OMB_COMPANION_ALLOW_CLEARTEXT_LAN`, as the Node sidecar reads
        // it), and with nothing configured the listener still binds
        // loopback and advertises nothing a phone could not connect to.
        // The listener itself also stays off until it is turned on.
        let lanPolicy = CompanionLANPolicy.read()
        let listenerOptions = NativeCompanionServer.ListenerOptions(
            allowCleartextLAN: lanPolicy.allowCleartextLAN
        )
        let advertisement = listenerOptions.allowCleartextLAN
            ? CompanionListenerController.defaultAdvertisement(computerName: Host.current().localizedName)
            : nil
        let storeURL = policyStore.dataDir
            .appendingPathComponent("native", isDirectory: true)
            .appendingPathComponent("companion.sqlite")
        self.nativeSidebarPreferences = MacSidebarPreferencesStore(nativeStoreURL: storeURL)
        self.nativeAttachmentStore = NativeMacChatAttachmentStore(
            directory: storeURL.deletingLastPathComponent().appendingPathComponent("attachments", isDirectory: true),
            legacyRecordingsDirectory: policyStore.dataDir.appendingPathComponent("attachments", isDirectory: true)
        )
        // The paired fleet's durable home, beside the listener's store:
        // digests only, so a paired phone survives an app restart.
        let deviceStoreURL = storeURL.deletingLastPathComponent()
            .appendingPathComponent("devices.json")
        // Session-owned composition pieces: the supervisor is created now
        // (no disk I/O) and injected into the listener graph on first start,
        // so the session reads the one supervised-process count its drain
        // counters use.  The box ferries the built runtime back out for
        // quit-time drain; it stays empty while the setting is off, and an
        // empty box honestly reads as nothing to drain.
        let nativeProcessSupervisor = ProcessSupervisorActor()
        let nativeRuntimeBox = MacNativeRuntimeBox()
        self.nativeProcessSupervisor = nativeProcessSupervisor
        self.nativeRuntimeBox = nativeRuntimeBox
        // BF-2705: the listener and the chat window share one native runtime,
        // opened by whichever needs it first.  A store of the app's own,
        // under the Mac's data directory; where the native engine's store
        // finally lives is BF-2504's call, and this path is the provisional
        // one the BF-2590 PR named.  Workspaces are confined beside it.
        //
        // BF-2710: on the first launch with no harness plist under any label
        // it has used, the legacy `bots.json` and `messages.db` are copied
        // into that store before the stored bots register, so the window
        // opens with the bots the harness had.  Beside an installed harness
        // nothing is copied.
        let legacyImport = NativeLegacyStoreImport.forMacDataDirectory(
            policyStore.dataDir,
            harnessPlists: Self.harnessAgentLabels.map { startupPolicyStore.launchAgentPlist(label: $0) }
        )
        self.recordingImport = legacyImport
        let nativeRuntimeHost = NativeMacRuntimeHost(prepare: { database in
            switch await legacyImport.runIfNeeded(into: database) {
            case .imported(let bots, let threads, let messages, let parityVerified):
                NSLog(
                    "BF-2710: imported %ld bots, %ld threads and %ld messages from the legacy store (parity %@)",
                    bots, threads, messages, parityVerified ? "verified" : "NOT verified"
                )
            case .failed(let reason):
                NSLog("BF-2710: the legacy store import failed and will be tried again next launch: %@", reason)
            case .skipped:
                break
            }
        }) {
            try FileManager.default.createDirectory(
                at: storeURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let database = try DatabaseService(path: storeURL.path)
            let workspacesRoot = storeURL.deletingLastPathComponent()
                .appendingPathComponent("workspaces", isDirectory: true)
            let macRuntime = NativeMacCompanionRuntime(
                database: database,
                workspacesRoot: workspacesRoot,
                processSupervisor: nativeProcessSupervisor,
                credentials: DatabaseCliLoginCredentials(database: database)
            )
            nativeRuntimeBox.store(macRuntime)
            return (database, macRuntime)
        }
        self.nativeRuntimeHost = nativeRuntimeHost
        // BF-2690: the action behind the phone's "Open on Mac".  It brings the
        // app forward without reading the session, so it is given here, before
        // the session exists.  The gate it sits behind is mirrored from the
        // owner's Mac settings by `mirrorDesktopLaunchGate`.
        // The phone gets an installed-build snapshot, not the ability to
        // start or change the app's signed Sparkle updater.
        let bundle = Bundle.main
        let sparkleConfiguration = try? NativeUpdateConfiguration(
            feedURL: bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String,
            publicKey: bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        )
        let installedMacBuild = sparkleConfiguration.map { _ in
            MacInstalledBuild(
                version: bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                sourceCommit: bundle.object(forInfoDictionaryKey: "SOURCE_COMMIT") as? String ?? ""
            )
        }
        let backend = NativeCompanionListenerBackend(
            port: 0,
            options: listenerOptions,
            desktopLaunch: CompanionDesktopLaunchWiring(
                onDesktopOpen: { await MacSession.bringApplicationForward() }
            )
        ) { desktopLaunch in
            // Inject the shared native runtime so the wait routes serve
            // instead of answering 503.  The server retains the runtime (and
            // through it the graph's actors); the listener stays default-off
            // and stop stays socket-only.
            let opened = try nativeRuntimeHost.open()
            let database = opened.database
            let macRuntime = opened.runtime
            // BF-2689 composition: the host registered every stored bot that
            // derives a native profile, with its real driver, so satisfied
            // waits dispatch instead of holding unclaimed.  Registration is
            // best-effort per bot — a bot that cannot register stays
            // admission-held and is named in the log, never substituted.
            Task {
                let report = await opened.registration.value
                if let loadFailure = report.loadFailure {
                    NSLog("BF-2689: stored bots could not be loaded for native registration: %@", loadFailure)
                }
                for skip in report.skipped {
                    NSLog("BF-2689: bot %@ not registered natively: %@", skip.botId, skip.reason)
                }
            }
            return NativeCompanionServer(
                database: database,
                deviceStoreURL: deviceStoreURL,
                config: CompanionServerConfig(
                    allowRemoteDesktopLaunch: desktopLaunch.allowRemoteDesktopLaunch
                ),
                approvalRelay: NativeMacApprovalRelay(store: hostStore),
                nativeRuntime: macRuntime.runtime,
                pairedChatHost: opened,
                onDesktopOpen: desktopLaunch.onDesktopOpen,
                installedMacBuild: installedMacBuild
            )
        }
        self.companionListener = CompanionListenerController(
            backend: backend,
            policyStore: policyStore,
            advertisement: advertisement
        )
        self.companionListenerEnabled = self.companionListener.isEnabled
        self.nativeListenerBackend = backend
        self.companionListener.onStateChange = { [weak self] state in
            self?.companionListenerState = state
        }
        self.tellTheListenerThePlacement()
        // A surface that reads the servers through the session, like the
        // Fleet menu's list of servers (BF-2721), has to hear when they
        // change:  a nested object's changes do not reach an observer of the
        // object that holds it.
        self.servers.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &serversTelling)
    }

    public var unreadSummary: MacUnreadBadgeSummary {
        MacUnreadBadgeSummary.from(state: state)
    }

    public var menubarState: MacMenubarState {
        #if os(macOS)
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #else
        let reduceMotion = false
        #endif
        return MacMenubarState.from(
            state: state,
            isConnected: status.isConnected,
            allBotsPaused: allBotsPaused,
            reduceMotion: reduceMotion
        )
    }

    public var selectedBotId: String? {
        get {
            if case .bot(let id) = selection { return id }
            return nil
        }
        set {
            if let id = newValue {
                selection = .bot(id)
            } else if case .bot = selection {
                selection = nil
            }
        }
    }

    public var selectedRoomId: String? {
        get {
            if case .room(let id) = selection { return id }
            return nil
        }
        set {
            if let id = newValue {
                selection = .room(id)
            } else if case .room = selection {
                selection = nil
            }
        }
    }

    public var activeBot: Bot? {
        if let id = selectedBotId {
            return state.bots.first { $0.hidden != true && $0.id.utf8.elementsEqual(id.utf8) }
        }
        if selection == nil {
            return BotOrganize.visibleSelection(nil, among: state.bots)
        }
        return nil
    }

    private func reconcileVisibleBot() {
        guard selectedRoomId == nil else { return }
        let next = BotOrganize.visibleSelection(selectedBotId, among: state.bots)
        if let selectedBotId, let next, selectedBotId.utf8.elementsEqual(next.id.utf8) { return }
        guard selectedBotId != nil || next != nil else { return }
        waitingThreadPin.clear()
        selectedThreadId = nil
        selection = next.map { .bot($0.id) }
        syncViewedThreadPin()
    }

    public var activeRoom: Room? {
        guard let id = selectedRoomId else { return nil }
        return state.rooms.first(where: { $0.id == id })
    }

    struct MessagePinTarget {
        let composer: ComposerTarget
        let messageID: String
        let expectedPinnedMessageID: String?

        var clearsPin: Bool { expectedPinnedMessageID?.utf8.elementsEqual(messageID.utf8) == true }
        var title: String {
            if clearsPin { return "Unpin Message" }
            if case .bot = composer.destination, expectedPinnedMessageID != nil { return "Replace Pinned Message" }
            return "Pin Message"
        }
    }

    struct NativePinCandidateRequest: Equatable {
        let target: ComposerTarget
        let transcriptRevision: HydrationToken
    }

    @Published private var nativePinCandidates: (request: NativePinCandidateRequest, ids: Set<Data>)?

    func nativePinCandidateRequest(for target: ComposerTarget) -> NativePinCandidateRequest? {
        guard writablePinBot(for: target) != nil else { return nil }
        return NativePinCandidateRequest(target: target, transcriptRevision: state.hydrationToken)
    }

    func loadNativePinCandidates(_ request: NativePinCandidateRequest) async {
        guard nativePinCandidateRequest(for: request.target) == request, let chat = nativeReactionChat,
              case let .bot(id) = request.target.destination else { return }
        // The native transcript shows imported history chronologically. SQLite
        // confirms which rows belong to the current branch before exposing actions.
        let messageIDs = state.macConversationProjection(for: request.target.threadId).visible
            .filter { $0.queued != true && BotOrganize.canPin($0) }
            .map(\.id)
        let ids = (try? await chat.botMessagePinCandidates(
            botId: id, threadId: request.target.threadId, messageIds: messageIDs
        )) ?? []
        guard nativePinCandidateRequest(for: request.target) == request else { return }
        nativePinCandidates = (request, ids)
    }

    func messagePinTarget(for message: Message, in target: ComposerTarget) -> MessagePinTarget? {
        guard message.queued != true, BotOrganize.canPin(message), isVisiblePinRow(message.id, in: target) else { return nil }
        let currentID: String?
        if let room = writablePinRoom(for: target) {
            currentID = room.pinnedMessageId
        } else if let bot = writablePinBot(for: target) {
            currentID = bot.pinnedMessageId
        } else { return nil }
        return MessagePinTarget(composer: target, messageID: message.id, expectedPinnedMessageID: currentID)
    }

    func messagePinAnchor(for target: ComposerTarget) -> MacMessagePinAnchor? {
        if let room = readablePinRoom(for: target) {
            return MacMessagePinAnchor(target: target, room: room)
        }
        if let bot = writablePinBot(for: target) {
            return MacMessagePinAnchor(target: target, nativeBot: bot)
        }
        return nil
    }

    func visiblePinnedMessage(_ pin: MacMessagePinAnchor, in rows: [Message]) -> Message? {
        guard let row = pin.message(in: rows) else { return nil }
        if case .bot = pin.target.destination, !isConfirmedNativePinRow(row.id, in: pin.target) { return nil }
        return row
    }

    func loadMessagePinContext(_ pin: MacMessagePinAnchor) async throws -> [Message] {
        try Task.checkCancellation()
        guard messagePinAnchor(for: pin.target) == pin else { throw CancellationError() }
        let page: ThreadPage
        if let bot = writablePinBot(for: pin.target), let chat = nativeReactionChat {
            page = try await chat.botMessagePinContext(
                botId: bot.id, threadId: pin.target.threadId, messageId: pin.messageID, limit: MacMessagePinAnchor.contextLimit
            )
        } else {
            page = try await transcriptContext(around: pin.messageID, in: pin.target, limit: MacMessagePinAnchor.contextLimit)
        }
        try Task.checkCancellation()
        guard messagePinAnchor(for: pin.target) == pin else { throw CancellationError() }
        guard let messages = pin.context(in: page) else { throw ConversationFindError.missingMessage }
        return messages
    }

    func applyMessagePin(_ action: MessagePinTarget) async {
        let target = action.composer
        guard isVisiblePinRow(action.messageID, in: target) else { return }
        let matchesExpected: (String?) -> Bool = {
            $0.map { Data($0.utf8) } == action.expectedPinnedMessageID.map { Data($0.utf8) }
        }
        let next = action.clearsPin ? nil : action.messageID
        do {
            if let bot = writablePinBot(for: target), matchesExpected(bot.pinnedMessageId), let chat = nativeReactionChat {
                try await chat.setBotMessagePin(
                    botId: bot.id, threadId: target.threadId, pinnedMessageId: next, expectedPinnedMessageId: action.expectedPinnedMessageID
                )
            } else if let room = writablePinRoom(for: target), matchesExpected(room.pinnedMessageId) {
                if target.address.host == .nativeThisMac, let chat = nativeReactionChat {
                    try await chat.setRoomMessagePin(
                        roomId: room.id, threadId: target.threadId, pinnedMessageId: next,
                        expectedPinnedMessageId: action.expectedPinnedMessageID
                    )
                } else if let client = transcriptHarness(for: target) {
                    try await client.setRoomMessagePin(
                        id: room.id, threadId: target.threadId, pinnedMessageId: next,
                        expectedPinnedMessageId: action.expectedPinnedMessageID
                    )
                } else { return }
            } else {
                return
            }
            // Fold authoritative store or harness events instead of racing a later pin change.
            if writablePinRoom(for: target) != nil || writablePinBot(for: target) != nil {
                conversationActionErrorMessage = nil
            }
        } catch {
            if writablePinRoom(for: target) != nil || writablePinBot(for: target) != nil {
                conversationActionErrorMessage = error.localizedDescription
            }
        }
    }

    private func isVisiblePinRow(_ id: String, in target: ComposerTarget) -> Bool {
        if case .bot = target.destination {
            return isConfirmedNativePinRow(id, in: target)
        }
        return state.macConversationProjection(for: target.threadId).visible.contains {
            $0.id.utf8.elementsEqual(id.utf8) && $0.queued != true && BotOrganize.canPin($0)
        }
    }

    private func isConfirmedNativePinRow(_ id: String, in target: ComposerTarget) -> Bool {
        guard let candidates = nativePinCandidates, candidates.request.target == target,
              nativePinCandidateRequest(for: target) == candidates.request else { return false }
        return candidates.ids.contains(Data(id.utf8))
    }

    private func writablePinBot(for target: ComposerTarget) -> Bot? {
        guard !Task.isCancelled, composerTarget == target, nativeReactionChat != nil, let bot = activeBot,
              MacMessagePinAnchor.isWritableNativeBotMain(target: target, bot: bot) else { return nil }
        return bot
    }

    private func readablePinRoom(for target: ComposerTarget) -> Room? {
        guard !Task.isCancelled, composerTarget == target,
              status.isConnected,
              (target.address.host == .nativeThisMac && nativeChat != nil) || transcriptHarness(for: target) != nil,
              case let .room(id) = target.destination, let room = activeRoom,
              room.id.utf8.elementsEqual(id.utf8), room.threadId.utf8.elementsEqual(target.threadId.utf8) else { return nil }
        return room
    }

    private func writablePinRoom(for target: ComposerTarget) -> Room? {
        guard let room = readablePinRoom(for: target),
              target.address.host != .nativeThisMac || nativeReactionChat != nil,
              room.supportsScopedMessagePins == true else { return nil }
        return room
    }

    public var activeTitle: String {
        if let bot = activeBot { return bot.name }
        if let room = activeRoom { return room.name }
        return "BotFleet"
    }

    public var activeSubtitle: String {
        if let bot = activeBot { return bot.modelSelection.model }
        if let room = activeRoom { return "\(room.memberIds.count) members" }
        return ""
    }

    public var activeThreadId: String? {
        if case .room = selection { return activeRoom?.threadId }
        return selectedThreadId ?? activeBot?.threadId
    }

    typealias ComposerTarget = MacComposerTarget

    private struct NativeAttachmentAttempt {
        let submission: MacComposerSubmission
        let prompt: String
        let batch: NativeMacChatAttachmentStore.Batch
    }

    var composerTarget: ComposerTarget? {
        targetForComposer(threadId: activeThreadId)
    }

    var hostedJobConversation: ComposerTarget? {
        guard harnessClient != nil else { return nil }
        return composerTarget
    }

    func hostedBackgroundJobs(for conversation: ComposerTarget) -> [JobSnapshot] {
        guard hostedJobConversation == conversation else { return [] }
        return (state.jobsByThread[conversation.threadId] ?? []).filter {
            $0.threadId.utf8.elementsEqual(conversation.threadId.utf8)
        }
    }

    func loadHostedJobs(for conversation: ComposerTarget) async {
        guard !Task.isCancelled, hostedJobConversation == conversation, let client = harnessClient else { return }
        let previous = state.jobsByThread[conversation.threadId]
        guard let jobs = try? await client.jobs(followsRedirects: false),
              !Task.isCancelled, hostedJobConversation == conversation, state.jobsByThread[conversation.threadId] == previous
        else { return }
        state.setJobs(jobs.filter {
            $0.threadId.utf8.elementsEqual(conversation.threadId.utf8)
        }, forThread: conversation.threadId)
    }

    func isCurrentJobVisit(_ selection: MacJobStopSelection) -> Bool {
        !Task.isCancelled && hostedJobConversation == selection.conversation
            && composerNavigationRevision == selection.visit
    }

    private func canStopHostedJobs(_ selection: MacJobStopSelection) -> Bool {
        let target = selection.conversation
        guard isCurrentJobVisit(selection), let source = fleetSearchTarget else { return false }
        return fleetSearchConversation(target.destination, threadID: target.threadId, target: source) == target
    }

    /// Reload the job identities before the first write.  Even Stop All sends
    /// individual IDs so work that arrived after confirmation is never included.
    func requestJobStops(_ selection: MacJobStopSelection) async throws -> MacJobStopReport {
        let target = selection.conversation
        guard canStopHostedJobs(selection), let client = harnessClient,
              selection.isCurrent(conversation: target, visit: selection.visit, jobs: hostedBackgroundJobs(for: target))
        else { return .stale }
        let fresh = try await client.jobs(followsRedirects: false, requiringStopAcknowledgement: true)
        guard canStopHostedJobs(selection),
              selection.isCurrent(conversation: target, visit: selection.visit, jobs: fresh),
              selection.isCurrent(conversation: target, visit: selection.visit, jobs: hostedBackgroundJobs(for: target))
        else { return .stale }

        let report = await selection.submit(
            current: { self.canStopHostedJobs(selection) },
            stillRunning: {
                selection.stillMatches($0, preflight: fresh, live: self.hostedBackgroundJobs(for: target))
            },
            send: { try await client.requestHostedJobStop($0) }
        )
        if isCurrentJobVisit(selection) { await loadHostedJobs(for: target) }
        return report
    }

    func isCurrentJobOutput(_ target: MacJobOutputTarget) -> Bool {
        target.isCurrent(conversation: hostedJobConversation, jobs: hostedBackgroundJobs(for: target.conversation))
    }

    func readJobOutput(_ target: MacJobOutputTarget) async throws -> JobOutput? {
        guard let client = harnessClient else { throw CancellationError() }
        return try await target.read(whileCurrent: { isCurrentJobOutput(target) }) { id in
            try await client.jobOutput(id: id, followsRedirects: false)
        }
    }

    var chatFileConnection: MacChatFileConnection? {
        guard status.isConnected, let composerHost, harnessClient != nil || nativeChat != nil else { return nil }
        return MacChatFileConnection(generation: connectionGeneration, host: composerHost)
    }

    var chatFileConversations: [MacChatFileConversation] {
        guard let connection = chatFileConnection else { return [] }
        return MacChatFileConversation.authorized(bots: state.bots, rooms: state.rooms, connection: connection)
    }

    private func requireChatFileConversation(_ target: ComposerTarget) throws -> MacChatFileConversation {
        try Task.checkCancellation()
        guard chatFileConnection?.owns(target) == true,
              let conversation = chatFileConversations.first(where: { $0.target == target }) else { throw CancellationError() }
        return conversation
    }

    func chatFileHistoryPage(for target: ComposerTarget, before: String?) async throws -> (messages: [Message], hasMore: Bool) {
        _ = try requireChatFileConversation(target)
        if let before, !Self.isTranscriptRouteID(before) { throw CancellationError() }
        let page: ThreadPage
        if let nativeChat {
            if let before {
                page = try await nativeChat.olderTranscript(threadId: target.threadId, before: before)
            } else {
                let recent = try await nativeChat.recentTranscript(threadId: target.threadId)
                _ = try requireChatFileConversation(target)
                return recent
            }
        } else if let client = harnessClient {
            page = try await client.messages(threadId: target.threadId, before: before, limit: 50)
        } else {
            throw CancellationError()
        }
        _ = try requireChatFileConversation(target)
        return (page.messages, page.hasMore == true)
    }

    /// Validate the stored occurrence again, then open its conversation passively.
    func openChatFileConversation(_ item: MacChatFileItem) async throws {
        let target = item.id.target
        _ = try requireChatFileConversation(target)
        let page: ThreadPage
        if let nativeChat {
            page = try await nativeChat.transcript(threadId: target.threadId, around: item.id.messageID, limit: 5)
        } else if let client = harnessClient {
            page = try await client.messages(threadId: target.threadId, around: item.id.messageID, limit: 5)
        } else {
            throw CancellationError()
        }
        let conversation = try requireChatFileConversation(target)
        guard item.isStillReferenced(in: page.messages, conversation: conversation) else {
            throw ConversationFindError.missingMessage
        }
        waitingThreadPin.clear()
        selectedThreadId = nil
        selection = .bot(conversation.botID)
        selectedThreadId = target.threadId
        syncViewedThreadPin()
    }

    func composerDraft(for target: ComposerTarget) -> MacComposerDraft {
        composerDrafts[target]
    }

    func setComposerText(_ text: String, for target: ComposerTarget) {
        guard composerTarget == target, !text.utf8.elementsEqual(composerDraft(for: target).text.utf8) else { return }
        composerDrafts.update(target, whileCurrent: composerTarget) { $0.text = text }
        if nativeBackupSendError != nil { nativeBackupSendError = nil }
        if newConversationError != nil { newConversationError = nil }
    }

    func composerSubmission(for target: ComposerTarget) -> MacComposerSubmission? {
        guard composerTarget == target else { return nil }
        return composerDrafts.submission(to: target)
    }

    func finishSideQuestion(_ submission: MacComposerSubmission) {
        composerDrafts.didSend(submission, includeAttachments: false)
    }

    struct NativePresetCard {
        let composer: ComposerTarget
        let turnId: UUID
        let question: NativeCodexPresetQuestion
    }

    var visibleNativePresetCard: NativePresetCard? {
        guard let target = composerTarget, let card = nativePresetCards[target.threadId],
              target.generation == card.composer.generation,
              target.threadId.utf8.elementsEqual(card.composer.threadId.utf8),
              case .bot(let botId) = target.destination,
              case .bot(let cardBotId) = card.composer.destination,
              botId.utf8.elementsEqual(cardBotId.utf8),
              nativeTurns[target.threadId]?.id == card.turnId
        else { return nil }
        return card
    }

    func answerNativePreset(_ choice: String, for card: NativePresetCard) async -> Bool {
        guard !Task.isCancelled, let visible = visibleNativePresetCard,
              visible.turnId == card.turnId, visible.question.id == card.question.id,
              let questions = nativeTurns[visible.composer.threadId]?.questions else { return false }
        return await questions.answer(questionID: visible.question.id, choice: choice)
    }

    struct StopTarget: Equatable {
        enum Source: Equatable {
            case hosted
            case native(turnID: UUID)
            case nativeQueue(submissionID: UUID, rowID: Data)
        }

        let composer: ComposerTarget
        let source: Source
    }

    var composerStopTarget: StopTarget? {
        if let composer = composerTarget, let botId = nativeQueueBotID(for: composer),
           let queued = nativeQueuedTurns[Data(composer.threadId.utf8)],
           queued.botId.utf8.elementsEqual(botId.utf8) {
            return StopTarget(
                composer: composer,
                source: .nativeQueue(submissionID: queued.submissionID, rowID: Data(queued.id.utf8))
            )
        }
        guard let target = targetForComposer(threadId: interruptTargetThreadId) else { return nil }
        if nativeChat != nil {
            guard let turn = nativeTurns[target.threadId] else { return nil }
            return StopTarget(composer: target, source: .native(turnID: turn.id))
        }
        return StopTarget(composer: target, source: .hosted)
    }

    var canStopActiveTurn: Bool {
        guard let target = composerStopTarget else { return false }
        switch target.source {
        case .native, .nativeQueue:
            return true
        case .hosted:
            return client != nil && (activeStreamingText != nil || activeBot?.busy == true)
        }
    }

    private func targetForComposer(threadId: String?) -> ComposerTarget? {
        guard let host = composerHost, let threadId else { return nil }
        let destination: SidebarSelection
        if let bot = activeBot {
            destination = .bot(bot.id)
        } else if let room = activeRoom {
            destination = .room(room.id)
        } else {
            return nil
        }
        let address = MacComposerDraftAddress(host: host, destination: destination, threadId: threadId)
        return ComposerTarget(generation: connectionGeneration, address: address)
    }

    public var activeMessages: [Message] {
        guard let threadKey = activeThreadId else { return [] }
        return state.messages[threadKey] ?? []
    }

    /// Returns the previously oldest message so the window can keep it in view.
    func loadOlderTranscript(for target: ComposerTarget) async -> String? {
        let threadId = target.threadId
        guard status.isConnected, composerTarget == target, state.hasMore[threadId] == true,
              let cursor = state.messages[threadId]?.first?.id,
              !loadingOlderTranscripts.contains(threadId) else { return nil }

        loadingOlderTranscripts.insert(threadId)
        olderTranscriptErrors.removeValue(forKey: threadId)
        defer {
            if connectionGeneration == target.generation { loadingOlderTranscripts.remove(threadId) }
        }

        do {
            let page: ThreadPage
            if let nativeChat {
                page = try await nativeChat.olderTranscript(threadId: threadId, before: cursor)
            } else if let client {
                page = try await client.messages(threadId: threadId, before: cursor, limit: 50)
            } else {
                return nil
            }
            guard composerTarget == target, !Task.isCancelled,
                  state.messages[threadId]?.first?.id == cursor else { return nil }
            state.prepend(page, toThread: threadId)
            return state.messages[threadId]?.first?.id == cursor ? nil : cursor
        } catch {
            guard composerTarget == target, !Task.isCancelled else { return nil }
            olderTranscriptErrors[threadId] = "Could not load earlier messages.\u{00A0} Try again."
            return nil
        }
    }

    enum ConversationFindError: Error {
        case disconnected
        case missingMessage
    }

    var canFindConversation: Bool {
        guard status.isConnected, let target = composerTarget, Self.isTranscriptRouteID(target.threadId) else {
            return false
        }
        return nativeChat != nil || transcriptHarness(for: target) != nil
    }

    func findMessages(_ query: String, in target: ComposerTarget) async throws -> [SearchHit] {
        try Task.checkCancellation()
        guard canFindConversation, composerTarget == target else { throw ConversationFindError.disconnected }
        let hits: [SearchHit]
        if let nativeChat {
            hits = try await nativeChat.search(query, inThread: target.threadId)
        } else if let client = transcriptHarness(for: target) {
            hits = try await client.search(query, inThread: target.threadId)
        } else {
            throw ConversationFindError.disconnected
        }
        try Task.checkCancellation()
        guard status.isConnected, composerTarget == target else { throw CancellationError() }
        return hits.filter { $0.threadId.utf8.elementsEqual(target.threadId.utf8) }
    }

    func findMessageContext(_ hit: SearchHit, in target: ComposerTarget) async throws -> [Message] {
        guard hit.threadId.utf8.elementsEqual(target.threadId.utf8) else { throw ConversationFindError.disconnected }
        let page = try await transcriptContext(around: hit.messageId, in: target, limit: 25)
        guard page.messages.contains(where: { $0.id.utf8.elementsEqual(hit.messageId.utf8) }) else {
            throw ConversationFindError.missingMessage
        }
        return page.messages
    }

    private func transcriptContext(around messageID: String, in target: ComposerTarget, limit: Int) async throws -> ThreadPage {
        try Task.checkCancellation()
        guard canFindConversation, composerTarget == target else {
            throw ConversationFindError.disconnected
        }
        let page: ThreadPage
        if let nativeChat {
            page = try await nativeChat.transcript(threadId: target.threadId, around: messageID, limit: limit)
        } else if let client = transcriptHarness(for: target) {
            page = try await client.messages(threadId: target.threadId, around: messageID, limit: limit)
        } else {
            throw ConversationFindError.disconnected
        }
        try Task.checkCancellation()
        guard status.isConnected, composerTarget == target else { throw CancellationError() }
        return page
    }

    struct TranscriptCardTarget: Equatable {
        let composer: ComposerTarget
        let messageId: String
        let requestId: String
        let card: OptionCard
    }

    private struct TranscriptCardReplyKey: Hashable {
        var threadId: String
        var requestId: String
    }

    enum TranscriptCardReplyState: Equatable {
        case sending, sent, failed
    }

    func transcriptCardTarget(threadId: String, messageId: String, card: OptionCard) -> TranscriptCardTarget? {
        guard card.isPending, let requestId = card.requestId, !requestId.isEmpty,
              let composer = composerTarget, composer.threadId == threadId,
              transcriptHarness(for: composer) != nil, !isViewingOtherThread else { return nil }
        // The bot's active leaf only fences the bot's own conversation.  A
        // displayed thread that does not contain it (a room, another thread)
        // is checked against its own transcript instead of being blocked.
        let activeLeafId = activeBot?.activeLeafId.flatMap { leafId in
            state.messages[threadId]?.contains(where: { $0.id == leafId }) == true ? leafId : nil
        }
        guard state.visibleTranscript(forThread: threadId, activeLeafId: activeLeafId).contains(where: {
            $0.id == messageId && $0.kind == .options && $0.card == card
        }) else { return nil }
        return TranscriptCardTarget(composer: composer, messageId: messageId, requestId: requestId, card: card)
    }

    func transcriptCardReplyState(for target: TranscriptCardTarget) -> TranscriptCardReplyState? {
        transcriptCardReplies[TranscriptCardReplyKey(threadId: target.composer.threadId, requestId: target.requestId)]
    }

    func answerTranscriptCard(_ choice: String, for target: TranscriptCardTarget) async -> Bool {
        let threadId = target.composer.threadId
        let address = TranscriptCardReplyKey(threadId: threadId, requestId: target.requestId)
        guard let client = transcriptHarness(for: target.composer),
              transcriptCardTarget(threadId: threadId, messageId: target.messageId, card: target.card) == target,
              transcriptCardReplies[address] != .sending, transcriptCardReplies[address] != .sent,
              !Task.isCancelled else { return false }
        let offered = target.card.options.contains { $0.utf8.elementsEqual(choice.utf8) }
        let answer = offered ? choice : choice.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty, !target.card.isPermission || offered else { return false }
        guard let behavior = target.card.responseBehavior(for: answer) else {
            fleetActionErrorMessage = "This permission choice isn’t supported by BotFleet."
            return false
        }

        transcriptCardReplies[address] = .sending
        do {
            try await client.respond(
                threadId: threadId, requestId: target.requestId, behavior: behavior,
                message: behavior == "answer" ? answer : nil
            )
        } catch {
            if connectionGeneration == target.composer.generation, transcriptCardReplies[address] == .sending {
                transcriptCardReplies[address] = .failed
            }
            return false
        }
        guard connectionGeneration == target.composer.generation,
              transcriptCardReplies[address] == .sending else { return true }
        transcriptCardReplies[address] = .sent

        // A successful POST can mean the request was already closed.  Only
        // the stream or the server's settled copy changes the displayed card.
        if composerTarget == target.composer,
           let page = try? await client.messages(threadId: threadId, around: target.messageId, limit: 1),
           composerTarget == target.composer, transcriptCardReplies[address] == .sent,
           let settled = page.messages.first(where: {
               $0.id == target.messageId && $0.card?.requestId == target.requestId && $0.card?.isPending == false
           }),
           state.messages[threadId]?.contains(where: { $0.id == target.messageId && $0.card == target.card }) == true {
            state.apply(.messagePatch(threadId: threadId, message: settled))
            transcriptCardReplies.removeValue(forKey: address)
        }
        if transcriptCardReplies[address] == .sent {
            // The settled card may still arrive on the stream, which clears
            // this entry.  If it never does, do not strand the choices in
            // .sent: after a bounded wait the reply becomes retryable.
            let generation = target.composer.generation
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard let self, self.connectionGeneration == generation,
                      self.transcriptCardReplies[address] == .sent else { return }
                self.transcriptCardReplies[address] = .failed
            }
        }
        return true
    }

    /// Historical pixels live on the harness that owns the visible row.
    func historicalTranscriptImage(messageID: String, for target: ComposerTarget) async throws -> Data? {
        guard let client = transcriptHarness(for: target), Self.isTranscriptRouteID(messageID),
              state.messages[target.threadId]?.contains(where: {
                  $0.id == messageID && $0.kind == .screen && $0.hasImage == true
              }) == true, !Task.isCancelled else { return nil }
        let cacheKey = "\(target.threadId)/\(messageID)"
        if let cached = historicalImageCache[cacheKey] { return cached }
        let data = try await client.image(threadId: target.threadId, messageId: messageID, usesCache: false)
        guard composerTarget == target && !Task.isCancelled else { return nil }
        historicalImageCache[cacheKey] = data
        return data
    }

    func conversationImages(for target: ComposerTarget) -> [ConversationImage] {
        guard composerTarget == target, status.isConnected else { return [] }
        let usesNativeStore = target.address.host == .nativeThisMac && nativeChat != nil
        let usesHarness = transcriptHarness(for: target) != nil
        // Use the same rows as the Mac transcript, including earlier pages.
        return state.macConversationProjection(for: target.threadId).visible.flatMap { row in
            let references = ConversationImage.references(
                in: row, includesHostedImages: usesHarness || (usesNativeStore && row.role == .user)
            )
            guard usesNativeStore else { return references }
            return references.filter { reference in
                if case .attachment(_, let path) = reference.id.origin {
                    return nativeAttachmentStore.containsImagePath(path)
                }
                return true
            }
        }
    }

    func isCurrentConversationImageOriginal(_ reference: ConversationImage, for target: ComposerTarget) -> Bool {
        guard !Task.isCancelled, composerTarget == target, status.isConnected,
              let route = documentFeedbackRoute(for: target),
              conversationImages(for: target).contains(reference) else { return false }
        let scope: ConversationAttachment.TranscriptScope
        switch route.destination {
        case .activeBot: scope = .primary(activeLeafID: route.activeLeafID)
        case .retainedBot, .room: scope = .roomOrRetained
        }
        return reference.isCurrentOriginal(in: state, threadID: target.threadId, scope: scope)
    }

    func conversationImageOriginal(_ reference: ConversationImage, for target: ComposerTarget) async -> Data? {
        guard isCurrentConversationImageOriginal(reference, for: target),
              case .attachment(_, let path) = reference.id.origin else { return nil }
        let bytes: Data?
        if target.address.host == .nativeThisMac, nativeChat != nil {
            bytes = try? await nativeAttachmentStore.imageData(at: path)
        } else if let client = transcriptHarness(for: target) {
            bytes = try? await client.originalImage(for: reference)
        } else { return nil }
        guard isCurrentConversationImageOriginal(reference, for: target) else { return nil }
        return bytes
    }

    func conversationImageData(_ reference: ConversationImage, for target: ComposerTarget) async -> Data? {
        guard !Task.isCancelled, conversationImages(for: target).contains(reference),
              let row = state.macConversationProjection(for: target.threadId).visible.first(where: {
                  $0.id.utf8.elementsEqual(reference.id.messageID.utf8)
              }) else { return nil }
        let data: Data?
        switch reference.id.origin {
        case .screenshot:
            let inline: Data?
            if let png = row.png, png.utf8.count <= ChatAttachments.imageMaxBytes * 2 {
                inline = await Task.detached { () -> Data? in
                    guard let bytes = Data(base64Encoded: png), bytes.count <= ChatAttachments.imageMaxBytes,
                          ChatAttachments.sniffImageMIME(bytes) != nil else { return nil }
                    return bytes
                }.value
            } else {
                inline = nil
            }
            if let inline {
                data = inline
            } else {
                data = try? await historicalTranscriptImage(messageID: row.id, for: target)
            }
        case .attachment(_, let path):
            data = await attachedImageData(at: path, messageID: row.id, for: target)
        }
        guard !Task.isCancelled, conversationImages(for: target).contains(reference),
              let data, data.count <= ChatAttachments.imageMaxBytes,
              let mime = ChatAttachments.sniffImageMIME(data), ChatAttachments.isDisplayImageMIME(mime) else { return nil }
        return data
    }

    struct DocumentFeedbackTarget: Identifiable, Equatable {
        let id = UUID()
        let composer: ComposerTarget
        let destination: DocumentFeedbackDestination
        let messageID: String
        let prompt: String
        let attachment: DocumentFeedbackAttachment
        let file: ConversationAttachment

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }

        func refersToSameDocument(as other: Self) -> Bool {
            composer == other.composer && destination == other.destination
                && messageID.utf8.elementsEqual(other.messageID.utf8)
                && prompt.utf8.elementsEqual(other.prompt.utf8)
                && attachment.path.utf8.elementsEqual(other.attachment.path.utf8)
        }
    }

    private struct DocumentFeedbackRoute {
        let destination: DocumentFeedbackDestination
        let canWrite: Bool
        var activeLeafID: String? = nil
    }

    private func documentFeedbackRoute(for composer: ComposerTarget) -> DocumentFeedbackRoute? {
        guard Self.isTranscriptRouteID(composer.threadId) else { return nil }
        switch composer.destination {
        case .bot(let id):
            guard Self.isTranscriptRouteID(id), let bot = activeBot, bot.id.utf8.elementsEqual(id.utf8) else { return nil }
            let primary = bot.threadId.utf8.elementsEqual(composer.threadId.utf8)
            let tasks = (bot.tasks ?? []).filter { $0.threadId.utf8.elementsEqual(composer.threadId.utf8) }
            guard tasks.count <= 1, primary || tasks.count == 1 else { return nil }
            return DocumentFeedbackRoute(
                destination: primary ? .activeBot(id) : .retainedBot(id),
                canWrite: bot.supportsFileComments == true && tasks.first?.archivedAt == nil,
                activeLeafID: primary ? bot.activeLeafId : nil
            )
        case .room(let id):
            guard Self.isTranscriptRouteID(id), let room = activeRoom, room.id.utf8.elementsEqual(id.utf8),
                  room.threadId.utf8.elementsEqual(composer.threadId.utf8) else { return nil }
            let tasks = (room.tasks ?? []).filter { $0.threadId.utf8.elementsEqual(composer.threadId.utf8) }
            guard tasks.count <= 1 else { return nil }
            return DocumentFeedbackRoute(
                destination: .room(id), canWrite: room.supportsFileComments == true && tasks.first?.archivedAt == nil
            )
        }
    }

    func documentFeedbackTarget(message: Message, threadID: String, path: String) -> DocumentFeedbackTarget? {
        guard message.role == .user, message.kind == .text, Self.isTranscriptRouteID(message.id),
              let composer = composerTarget, composer.threadId.utf8.elementsEqual(threadID.utf8),
              let route = documentFeedbackRoute(for: composer),
              let prompt = message.text,
              let attachment = DocumentFeedbackAttachment.referenced(in: prompt).first(where: {
                  $0.path.utf8.elementsEqual(path.utf8)
              }), let file = ConversationAttachment(threadID: threadID, message: message, path: path) else { return nil }
        let target = DocumentFeedbackTarget(
            composer: composer, destination: route.destination, messageID: message.id, prompt: prompt,
            attachment: attachment, file: file
        )
        return isDocumentFeedbackCurrent(target) ? target : nil
    }

    func isDocumentFeedbackCurrent(_ target: DocumentFeedbackTarget) -> Bool {
        let composer = target.composer
        let local = composer.address.host == .nativeThisMac
        let connected = local ? (isNativeConnection && nativeChat != nil) : (transcriptHarness(for: composer) != nil)
        guard connected, let route = documentFeedbackRoute(for: composer),
              route.destination == target.destination, let stored = state.messages[composer.threadId] else { return false }
        let matches = stored.filter { $0.id.utf8.elementsEqual(target.messageID.utf8) }
        guard matches.count == 1, let row = matches.first,
              row.role == .user, row.kind == .text, row.queued != true,
              row.text?.utf8.elementsEqual(target.prompt.utf8) == true else { return false }
        return isCurrentConversationAttachment(target.file, for: composer)
    }

    func canSendDocumentFeedback(_ target: DocumentFeedbackTarget) -> Bool {
        target.composer.address.host != .nativeThisMac && isDocumentFeedbackCurrent(target)
            && documentFeedbackRoute(for: target.composer)?.canWrite == true
    }

    func readDocument(for target: DocumentFeedbackTarget) async throws -> String {
        guard !Task.isCancelled, isDocumentFeedbackCurrent(target) else { throw CancellationError() }
        let text: String
        if target.composer.address.host == .nativeThisMac {
            guard let nativeChat else { throw CancellationError() }
            text = try await nativeChat.messageDocument(
                target.attachment, threadId: target.composer.threadId, messageId: target.messageID, prompt: target.prompt
            )
        } else {
            guard let client = transcriptHarness(for: target.composer) else { throw CancellationError() }
            text = try await client.documentText(for: target.attachment, in: target.file)
        }
        guard !Task.isCancelled, isDocumentFeedbackCurrent(target) else { throw CancellationError() }
        return text
    }

    func sendDocumentFeedback(
        _ submission: DocumentFeedbackDraft.Submission, for target: DocumentFeedbackTarget
    ) async throws -> SendMessageResult {
        guard !Task.isCancelled, isDocumentFeedbackCurrent(target),
              submission.comment.path.utf8.elementsEqual(target.attachment.path.utf8),
              let client = transcriptHarness(for: target.composer) else { throw CancellationError() }
        guard let route = documentFeedbackRoute(for: target.composer), route.canWrite else {
            throw DocumentFeedbackWriteUnavailable()
        }
        let result = try await client.sendDocumentFeedback(
            submission.comment, to: target.destination, threadID: target.composer.threadId,
            idempotencyKey: submission.idempotencyKey
        )
        guard !Task.isCancelled, isDocumentFeedbackCurrent(target) else { throw CancellationError() }
        return result
    }

    private struct DocumentFeedbackWriteUnavailable: LocalizedError {
        var errorDescription: String? { "Feedback is unavailable for this conversation." }
    }

    private func transcriptHarness(for target: ComposerTarget) -> CompanionClient? {
        guard composerTarget == target, status.isConnected, !isNativeConnection, nativeChat == nil,
              Self.isTranscriptRouteID(target.threadId) else { return nil }
        return client
    }

    /// Empty-composer Up Arrow is local draft reuse or a scoped hosted edit.
    func lastPrompt(for target: ComposerTarget) -> MacLastPrompt? {
        guard composerTarget == target, canSubmitMessage, !hasActiveTurnOnScreen, !isCreatingThread,
              activeRoom == nil, viewedThread == nil, case let .bot(botID) = target.destination,
              activeBot?.id.utf8.elementsEqual(botID.utf8) == true else { return nil }
        if target.address.host == .nativeThisMac {
            guard nativeReactionChat != nil, !nativeQueueUnavailable(for: target),
                  !shouldQueueNativeComposer(for: target) else { return nil }
        } else {
            guard transcriptHarness(for: target) != nil else { return nil }
        }
        return MacLastPrompt(
            target: target, visit: composerNavigationRevision, draft: composerDraft(for: target),
            state: state, draftRevision: composerDraftRevision
        )
    }

    func recallLastPrompt(_ prompt: MacLastPrompt, whileFocused: @MainActor () -> Bool) async {
        let target = prompt.target
        guard prompt.edit == nil, lastPrompt(for: target) == prompt, let chat = nativeReactionChat else { return }
        do {
            let page = try await chat.transcript(threadId: target.threadId, around: prompt.messageID, limit: 1)
            guard !Task.isCancelled, lastPrompt(for: target) == prompt,
                  page.messages.contains(where: prompt.matchesSource), whileFocused() else { return }
            setComposerText(prompt.text, for: target)
            conversationActionErrorMessage = nil
        } catch {
            guard !Task.isCancelled, lastPrompt(for: target) == prompt, whileFocused() else { return }
            conversationActionErrorMessage = "The original message couldn’t be loaded."
        }
    }

    func saveLastPrompt(_ prompt: MacLastPrompt, text: String) async throws {
        let target = prompt.target
        guard !Task.isCancelled, let action = prompt.edit, let leaf = prompt.leafID,
              case let .bot(botID) = target.destination, lastPrompt(for: target) == prompt,
              let client = transcriptHarness(for: target) else { throw APIError.status(code: 409, message: nil) }
        isSending = true
        defer { if connectionGeneration == target.generation { isSending = false } }
        _ = try await client.runScopedConversationAction(
            action, botID: botID, threadID: target.threadId, expectedLeafID: leaf, requestID: prompt.id, text: text
        )
        if composerTarget == target, composerNavigationRevision == prompt.visit { conversationActionErrorMessage = nil }
    }

    private static func isTranscriptRouteID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45 || byte == 95
        }
    }

    public var activeStreamingText: String? {
        guard let threadKey = activeThreadId else { return nil }
        return state.streaming[threadKey]
    }

    public var activeReasoningText: String? {
        guard let threadKey = activeThreadId else { return nil }
        return state.reasoning[threadKey]
    }

    // MARK: - Voice & System Sync

    private struct ComposerCapture: Equatable, Sendable {
        let attemptId: UUID
        let target: ComposerTarget
    }

    private var composerCapture: ComposerCapture?
    private var composerVoiceTarget: ComposerTarget?
    private var lastDictatedDraft: String?

    /// Begin from this conversation's draft and keep the capture bound to it.
    func toggleComposerDictation(for target: ComposerTarget) {
        guard composerTarget == target else { return }
        let draft = composerDraft(for: target).text
        let outcome = voiceEngine.tapMicrophoneButtonReportingOutcome(
            mode: .composerDictation,
            currentDraft: draft
        )
        switch outcome {
        case .startedCapture(let attemptId):
            let capture = ComposerCapture(attemptId: attemptId, target: target)
            composerCapture = capture
            composerVoiceTarget = target
            lastDictatedDraft = draft
            Task { @MainActor in
                await startComposerCapture(capture)
            }
        case .stoppedCapture:
            composerCapture = nil
            stopVoiceCapture()
        case .cancelledPendingStart:
            composerCapture = nil
        }
        voiceState = voiceEngine.state
        voiceRouteBanner = voiceEngine.routeBanner
    }

    private func reconcileComposerSelection() {
        let current = composerTarget
        if current != previousComposerTarget {
            previousComposerTarget = current
            composerNavigationRevision = UUID()
            if newConversationError != nil { newConversationError = nil }
            if nativeBackupSendError != nil { nativeBackupSendError = nil }
        }
        guard let target = composerVoiceTarget, target != current else { return }
        composerCapture = nil
        composerVoiceTarget = nil
        lastDictatedDraft = nil
        voiceEngine.stopCapture()
        stopVoiceCapture()
        voiceState = voiceEngine.state
        voiceRouteBanner = nil
    }

    private func isCurrentCapture(_ capture: ComposerCapture) -> Bool {
        composerCapture == capture && composerTarget == capture.target
    }

    private func applyDictatedText(_ text: String, for target: ComposerTarget) {
        guard let previous = lastDictatedDraft,
              previous.utf8.elementsEqual(composerDraft(for: target).text.utf8) else { return }
        setComposerText(text, for: target)
        lastDictatedDraft = text
    }

    /// Asks the system for microphone and speech access, then completes the
    /// attempt the engine is waiting on and opens the capture stack.
    private func startComposerCapture(_ capture: ComposerCapture) async {
        #if os(macOS)
        guard isCurrentCapture(capture) else { return }
        let outcome = await MacVoiceCaptureCoordinator.requestPermissions()
        guard isCurrentCapture(capture) else { return }
        let opened = voiceEngine.completeStartPermissionGrant(
            attemptId: capture.attemptId,
            micGranted: outcome.micGranted,
            speechGranted: outcome.speechGranted,
            hasInputDevice: outcome.hasInputDevice,
            localeSupported: outcome.localeSupported,
            micBusy: outcome.micBusy
        )
        voiceState = voiceEngine.state
        voiceRouteBanner = voiceEngine.routeBanner
        guard opened else {
            composerCapture = nil
            return
        }

        let coordinator = MacVoiceCaptureCoordinator(
            onPartialTranscript: { [weak self] partial, level in
                Task { @MainActor in
                    guard let self, self.isCurrentCapture(capture) else { return }
                    self.voiceEngine.receivePartialTranscript(partial, audioLevel: level)
                    self.voiceState = self.voiceEngine.state
                    // The composer is live while dictation runs:  the
                    // partials stream into it, exactly like the Electron
                    // composer, which shows the text typed before the
                    // microphone went on and then the latest partial.
                    if let liveDraft = self.voiceEngine.liveComposerDraft {
                        self.applyDictatedText(liveDraft, for: capture.target)
                    }
                }
            },
            onRecognitionEnded: { [weak self] end in
                Task { @MainActor in
                    guard let self, self.isCurrentCapture(capture) else { return }
                    self.handleVoiceCaptureEnded(end, for: capture.target)
                }
            }
        )
        voiceCaptureCoordinator = coordinator
        if !coordinator.start() {
            composerCapture = nil
            stopVoiceCapture()
            voiceEngine.handleMidSessionRecognitionFailure()
            voiceState = voiceEngine.state
        }
        #else
        _ = capture
        #endif
    }

    /// Leaves the recording state when the capture stack ends on its own.
    ///
    /// A recognizer that fails or finishes closes the microphone without a
    /// tap, so the session has to hear about it:  otherwise the composer
    /// keeps showing a recording that no longer exists.
    private func handleVoiceCaptureEnded(_ end: MacVoiceCaptureEnd, for target: ComposerTarget) {
        composerCapture = nil
        voiceCaptureCoordinator = nil
        voiceEngine.handleCaptureEnded(end)
        voiceState = voiceEngine.state
        switch end {
        case .recognitionFailed:
            // A failed recognition restores the text the user had before
            // dictating, so a half-transcribed fragment never stays behind
            // as if it were what they said.
            applyDictatedText(voiceEngine.currentDraft, for: target)
        case .completed:
            // The final transcript is already in the composer;  the engine
            // only stops.
            break
        }
        lastDictatedDraft = nil
    }

    /// Closes the microphone and stops recognition.
    private func stopVoiceCapture() {
        #if os(macOS)
        voiceCaptureCoordinator?.stop()
        voiceCaptureCoordinator = nil
        #endif
    }

    /// Routes a `botfleet://settings/...` deep link and presents Settings.
    public func routeSettingsDeepLink(_ url: URL) {
        if let section = MacSettingsDeepLinkRouter.section(for: url) {
            activeSettingsSection = section
            presentSettingsScene()
        }
    }

    #if os(macOS)
    /// Registers SwiftUI's `@Environment(\.openSettings)` action so every
    /// programmatic Settings trigger opens the native macOS 14+ `Settings`
    /// scene instead of relying on removed AppKit selectors.
    public func registerSettingsSceneOpener(_ opener: @escaping () -> Void) {
        settingsSceneOpener = opener
    }
    #endif

    /// Presents the app's Settings scene.
    public func presentSettingsScene() {
        #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
        if let opener = settingsSceneOpener {
            opener()
            if Self.settingsWindowIsPresent {
                Self.focusSettingsWindowIfPresent()
                return
            }
            // SwiftUI presents the Settings scene asynchronously, so a
            // window missing in this same runloop turn may still be on its
            // way.  Verify on the next main-queue turn; only discard the
            // opener and fall through to the AppKit fallbacks if the window
            // is still absent then.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if Self.settingsWindowIsPresent {
                    Self.focusSettingsWindowIfPresent()
                } else {
                    self.settingsSceneOpener = nil
                    self.presentSettingsViaAppKitFallbacks()
                }
            }
            return
        }
        presentSettingsViaAppKitFallbacks()
        #endif
    }

    #if os(macOS)
    private static var settingsWindowIsPresent: Bool {
        NSApp.windows.contains { $0.identifier?.rawValue == "com_apple_SwiftUI_Settings_window" }
    }

    /// The AppKit fallback chain for presenting Settings when no SwiftUI
    /// scene opener produced a window: the main-menu Settings item first,
    /// then the legacy `showSettingsWindow:` / `showPreferencesWindow:`
    /// selectors.
    private func presentSettingsViaAppKitFallbacks() {
        if Self.triggerMainMenuSettingsItem() {
            Self.focusSettingsWindowIfPresent()
            return
        }
        let settingsSelector = NSSelectorFromString("showSettingsWindow:")
        if NSApp.sendAction(settingsSelector, to: nil, from: nil) {
            Self.focusSettingsWindowIfPresent()
            return
        }
        let preferencesSelector = NSSelectorFromString("showPreferencesWindow:")
        _ = NSApp.sendAction(preferencesSelector, to: nil, from: nil)
        Self.focusSettingsWindowIfPresent()
    }
    #endif

    #if os(macOS)
    private static func triggerMainMenuSettingsItem() -> Bool {
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else {
            return false
        }
        let relevantModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
        guard let index = appMenu.items.firstIndex(where: { item in
            item.isEnabled
                && item.keyEquivalent == ","
                && item.keyEquivalentModifierMask.intersection(relevantModifiers) == .command
        }) else {
            return false
        }
        appMenu.performActionForItem(at: index)
        // Report success only when a Settings window actually opened; a
        // menu item that handles the action without opening Settings must
        // not suppress the selector fallbacks in the caller.
        return Self.settingsWindowIsPresent
    }

    private static func focusSettingsWindowIfPresent() {
        let focus = {
            if let settingsWindow = NSApp.windows.first(where: { window in
                window.identifier?.rawValue == "com_apple_SwiftUI_Settings_window"
            }) {
                settingsWindow.makeKeyAndOrderFront(nil)
            }
        }
        focus()
        DispatchQueue.main.async(execute: focus)
    }
    #endif

    /// Opens the app's Settings on the section that resolves a voice failure,
    /// and the system privacy pane when the failure needs one.
    public func openSettingsForVoiceFailure(_ failure: MacVoiceFailure) {
        activeSettingsSection = MacSettingsDeepLinkRouter.section(forVoiceFailure: failure)
        // Only the system privacy panes are opened externally.  The app's own
        // deep link is presented as the Settings scene, because the URL scheme
        // is not guaranteed to be registered.
        if let url = failure.settingsURL, url.scheme == "x-apple.systempreferences" {
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #endif
        }
        presentSettingsScene()
    }

    // MARK: - Menubar Actions

    /// Brings the registered chat window forward, including from the Dock.
    public func activateMainWindow() {
        #if os(macOS)
        if let mainWindow {
            NSApp.activate(ignoringOtherApps: true)
            if mainWindow.isMiniaturized { mainWindow.deminiaturize(nil) }
            mainWindow.makeKeyAndOrderFront(nil)
            return
        }
        #endif
        Self.bringApplicationForward()
    }

    /// Session-independent activation for the companion listener's desktop-launch
    /// action (BF-2690) and for sessions without a registered chat window.
    static func bringApplicationForward() {
        #if os(macOS)
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.isVisible }) {
            window.makeKeyAndOrderFront(nil)
        } else {
            NSApp.sendAction(NSSelectorFromString("reopen:"), to: nil, from: nil)
        }
        #endif
    }

    /// Brings the main window forward and puts the keyboard in the composer.
    public func focusComposer() {
        activateMainWindow()
        composerFocusToken &+= 1
    }

    /// Dictates a message from the menubar.
    public func beginMenubarDictation() {
        activateMainWindow()
        guard let target = composerTarget else { return }
        toggleComposerDictation(for: target)
    }

    /// Selects a bot that is waiting for the person.
    public func selectWaitingBot(_ item: MacWaitingBotItem) {
        selectedBotId = item.id
        waitingThreadPin.pin(threadId: item.threadId, botId: item.id)
        selectedThreadId = item.threadId
        activateMainWindow()
    }

    /// Drops a menubar thread pin once the sidebar selection moves on.
    ///
    /// The menubar pins the thread it opened, so a later sidebar pick has
    /// to release it:  otherwise the transcript on screen stays on the
    /// thread the menubar picked while the sidebar shows another bot.
    private func reconcileWaitingThreadPin() {
        if waitingThreadPin.dropIfSelectionMoved(toBotId: selectedBotId) {
            selectedThreadId = nil
            syncViewedThreadPin()
            return
        }
        // A thread picked for a bot cannot be carried into a room.
        if case .room = selection { selectedThreadId = nil }
        // A thread picked under another bot must not stay active when the
        // sidebar moves to a different bot: `activeThreadId` prefers the
        // picked thread, so without this the transcript keeps showing the
        // previous bot's conversation under the new bot's name.  The picked
        // thread survives only while it is the selected bot's own main
        // thread, one of its other conversations (BF-2727), or the thread
        // the menubar pinned for that bot.  A selected bot the roster does
        // not know (deleted, or a pick carried over from before a
        // reconnect) keeps no pick either: every legitimate in-session pick
        // is made while its bot is in the roster or pinned for it, so an
        // unknown bot means the pick is stale, not pending.
        if case .bot(let botId) = selection, let picked = selectedThreadId {
            let bot = state.bots.first(where: { $0.id == botId })
            let keepsPick = bot.map { picked == $0.threadId } ?? false
                || waitingThreadPin.threadId == picked
                || (bot == nil && waitingThreadPin.botId == botId)
                || MacThreadList.isOtherThread(picked, of: bot)
            if !keepsPick {
                selectedThreadId = nil
            }
        }
        syncViewedThreadPin()
    }

    /// Pauses or resumes every bot.
    public func togglePauseResumeAll() {
        allBotsPaused.toggle()
    }

    /// Opens the app's Settings.
    public func openSettings() {
        presentSettingsScene()
    }

    // MARK: - Where The Menu Bar Leads (BF-2729)

    /// Opens the data folder in Finder, making it first if this Mac has
    /// written nothing yet.  The folder is opened itself rather than
    /// revealed in its parent: it is a hidden folder by default, and a
    /// reveal would only show the home folder.
    public func openDataFolder() {
        #if os(macOS)
        let folder = policyStore.dataDir
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            guard NSWorkspace.shared.open(folder) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [
                    NSLocalizedDescriptionKey: "Finder did not open the folder.",
                ])
            }
            fleetActionErrorMessage = nil
        } catch {
            // A folder that cannot be made or opened is said in the place
            // the sidebar shows fleet actions, not left as a row that did nothing.
            fleetActionErrorMessage = "The data folder could not be opened: \(error.localizedDescription)"
        }
        #endif
    }

    /// Keeps repeated File › New Thread… actions from creating duplicate conversations.
    @Published public private(set) var isCreatingThread = false

    public var canCreateThreadOnActiveBot: Bool {
        guard let bot = activeBot, activeRoom == nil, !isCreatingThread,
              composerTarget.map({ !composerDrafts.submission(to: $0).hasPendingAttachmentImport }) != false else { return false }
        if nativeChat != nil {
            return !isSending && activeNativeTurnThreadId == nil
        }
        return client != nil && bot.busy != true
    }

    private func localNewConversationState(
        _ submission: MacComposerSubmission, checkingSource: Bool = false
    ) -> MacNewConversationCommand? {
        let target = submission.target
        guard MacNewConversationCommand.matches(submission.text, for: target),
              case .bot(let botID) = target.destination else { return nil }
        let available = status.isConnected && shownHost == .thisMac && nativeChat != nil
            && composerTarget == target && !isNativeComposerArchived
            && activeBot?.id.utf8.elementsEqual(botID.utf8) == true
            && activeBot?.hidden != true && activeBot?.isOff == false
        return MacNewConversationCommand.evaluate(
            submission, isAvailable: available,
            isBusy: (!checkingSource && isCreatingThread) || isSending || isNativeComposerBusy(for: target),
            hasMessages: nil
        )
    }

    /// A disconnected, archived or off bot needs a local state change first.
    /// The runtime and storage checks can be retried on a writable selection.
    var newConversationCheck: MacNewConversationCommand.Check? {
        guard let target = composerTarget,
              MacNewConversationCommand.matches(composerDraft(for: target).text, for: target),
              let submission = composerSubmission(for: target),
              localNewConversationState(submission, checkingSource: true) == .checking else { return nil }
        return .init(submission: submission, navigation: composerNavigationRevision)
    }

    func checkNewConversation(_ check: MacNewConversationCommand.Check?, retry: Bool = false) async {
        guard check == newConversationCheck else { return }
        guard let check, let chat = nativeChat, case .bot(let botId) = check.submission.target.destination else {
            // The argument and the live check are both nil here on the main actor.
            // Retire that obsolete read so a temporary loss of eligibility forces a fresh check.
            newConversationRead?.task.cancel()
            newConversationRead = nil
            if checkedNewConversation != nil { checkedNewConversation = nil }
            return
        }
        if !retry, checkedNewConversation?.check == check { return }
        if newConversationRead?.check != check || retry {
            newConversationRead?.task.cancel()
            if retry { newConversationError = nil }
            checkedNewConversation = nil
            let target = check.submission.target
            let task = Task { @MainActor [weak self] () -> MacNewConversationCommand in
                guard let self, await self.supportsNativeCommandThreadCreation(for: target) else {
                    return Task.isCancelled ? .readFailed : .unavailable
                }
                do {
                    let hasHistory = try await chat.hasNewConversationHistory(botId: botId, threadId: target.threadId)
                    try Task.checkCancellation()
                    return hasHistory ? .ready : .empty
                } catch {
                    return .historyFailure(error)
                }
            }
            newConversationRead = (UUID(), check, task)
        }
        // The view and a pending Return share one read.  A cancelled view must
        // not discard a result that a reserved submission is still awaiting.
        guard let read = newConversationRead else { return }
        let result = await read.task.value
        guard read.id == newConversationRead?.id else { return }
        newConversationRead = nil
        guard check == newConversationCheck else { return }
        checkedNewConversation = (check, result)
    }

    func newConversationCommand(for submission: MacComposerSubmission) -> MacNewConversationCommand? {
        let state = localNewConversationState(submission)
        guard state == .checking, let checkedNewConversation,
              checkedNewConversation.check == newConversationCheck,
              checkedNewConversation.check.submission.matchesDraft(of: submission) else { return state }
        return checkedNewConversation.result
    }

    /// Keep a typed command out of provider, backup and queue sends, even if admission fails.
    func startNewConversation(_ submission: MacComposerSubmission, navigationRevision: UUID) async {
        let target = submission.target
        func sameVisit() -> Bool {
            !Task.isCancelled && navigationRevision == composerNavigationRevision && composerTarget == target
        }
        func ready() -> Bool {
            sameVisit() && isCurrentSend(submission) && newConversationCommand(for: submission) == .ready
        }
        func explainRejection() {
            guard sameVisit(), let current = composerSubmission(for: target),
                  let state = newConversationCommand(for: current) else { return }
            if !submission.matchesDraft(of: current) {
                newConversationError = "Your draft changed.\u{00A0} Review it and try again."
            } else if state != .ready && state != .checking {
                newConversationError = state.hint
            } else {
                newConversationError = "Could not start a conversation.\u{00A0} Check this bot and try again."
            }
        }
        guard sameVisit(), isCurrentSend(submission),
              let initial = newConversationCommand(for: submission), initial.canSubmit else {
            explainRejection()
            return
        }
        guard composerDrafts.beginSend(submission, whileCurrent: composerTarget) else { return }
        defer { composerDrafts.finishSend(submission) }
        newConversationError = nil
        if initial == .checking { await checkNewConversation(newConversationCheck) }
        guard ready() else { explainRejection(); return }
        let supported = await supportsNativeCommandThreadCreation(for: target)
        guard ready() else { explainRejection(); return }
        guard supported else {
            if let check = newConversationCheck { checkedNewConversation = (check, .unavailable) }
            newConversationError = MacNewConversationCommand.unavailable.hint
            return
        }
        if await createThreadOnActiveBot(afterCommand: submission) {
            composerDrafts.didSend(submission, includeAttachments: false)
        } else if newConversationError == nil {
            explainRejection()
        }
    }

    func supportsNativeCommandThreadCreation(for target: ComposerTarget) async -> Bool {
        guard status.isConnected, composerTarget == target, nativeChat != nil,
              case .bot(let botId) = target.destination, let runtime = nativeRuntimeBox.runtime,
              let profile = await runtime.macExecutionContext.registeredProfile(forBotId: botId),
              profile.id.utf8.elementsEqual(botId.utf8),
              await runtime.runtime.engineSwitch.owner(for: botId) == .nativeSwift else { return false }
        return !Task.isCancelled && status.isConnected && composerTarget == target && nativeChat != nil
    }

    /// Opens a conversation on the selected bot without overriding a later
    /// choice of host, bot, or conversation while creation was in flight.
    @discardableResult
    public func createThreadOnActiveBot() async -> Bool {
        await createThreadOnActiveBot(afterCommand: nil)
    }

    private func createThreadOnActiveBot(afterCommand command: MacComposerSubmission?) async -> Bool {
        guard canCreateThreadOnActiveBot, let bot = activeBot else { return false }
        if let command {
            guard isCurrentSend(command), nativeChat != nil, newConversationCommand(for: command) == .ready else { return false }
        }
        let generation = connectionGeneration
        let previousRoute = composerTarget
        let previousNavigation = composerNavigationRevision
        isCreatingThread = true
        defer {
            if connectionGeneration == generation { isCreatingThread = false }
        }
        do {
            let updated: Bot
            let openedThreadId: String
            if let nativeChat {
                let thread = if let command {
                    try await nativeChat.createThread(botId: bot.id, afterConversation: command.target.threadId)
                } else {
                    try await nativeChat.createThread(botId: bot.id)
                }
                guard connectionGeneration == generation else { return false }
                guard var current = state.bots.first(where: { $0.id.utf8.elementsEqual(bot.id.utf8) }) else { return true }
                current.tasks = (current.tasks ?? []) + [thread]
                updated = current
                openedThreadId = thread.threadId
            } else {
                guard let client else { return false }
                updated = try await client.createTask(botId: bot.id)
                guard connectionGeneration == generation else { return false }
                openedThreadId = MacThreadList.addedThread(before: bot, after: updated)?.threadId ?? updated.threadId
            }
            let stillShowingOriginalSelection = composerNavigationRevision == previousNavigation
                && composerTarget == previousRoute && activeBot?.id.utf8.elementsEqual(bot.id.utf8) == true
            state.apply(.bot(updated))
            if stillShowingOriginalSelection {
                selectedThreadId = openedThreadId
                syncViewedThreadPin()
            }
            fleetActionErrorMessage = nil
            return true
        } catch {
            guard connectionGeneration == generation else { return false }
            if let command {
                if previousNavigation == composerNavigationRevision, isCurrentSend(command) {
                    newConversationError = error.localizedDescription
                }
            } else {
                fleetActionErrorMessage = error.localizedDescription
            }
            return false
        }
    }

    /// Opens the documentation in the default browser.
    public func openDocumentation() {
        #if os(macOS)
        NSWorkspace.shared.open(MacMenuDestinations.documentation)
        #endif
    }

    /// Says what a fleet action did, where the sidebar shows fleet actions.
    /// A failure is `fleetActionErrorMessage`; this is the other outcome, and
    /// the next action clears it.
    @Published public private(set) var fleetActionNotice: String?

    /// True while an export waits on the harness or on the save panel, so
    /// File's export actions cannot run at once.
    @Published public private(set) var isExporting = false
    private var conversationSaveTarget: ComposerTarget?
    private var conversationSaveLeafID: String?
    private var conversationSaveTask: Task<Void, Never>?
    #if os(macOS)
    private var conversationSavePanel: NSSavePanel?
    #endif

    public var canSaveThisConversation: Bool {
        !isExporting && savableConversationTarget != nil
    }

    private var savableConversationTarget: ComposerTarget? {
        guard let target = composerTarget, status.isConnected,
              NativeConversationTranscriptExport.isOwned(target, in: state) else { return nil }
        if target.address.host == .nativeThisMac {
            return nativeStore != nil && nativeChat != nil ? target : nil
        }
        return transcriptHarness(for: target) != nil ? target : nil
    }

    var conversationStepsTarget: ComposerTarget? {
        guard let target = savableConversationTarget, activeBot?.hidden != true else { return nil }
        return target
    }

    var nativeVersionsTarget: ComposerTarget? {
        guard let target = savableConversationTarget, target.address.host == .nativeThisMac,
              case let .bot(id) = target.destination, let bot = activeBot, bot.hidden != true,
              bot.id.utf8.elementsEqual(id.utf8) else { return nil }
        return target
    }

    func importedVersions(for target: ComposerTarget) async throws -> NativeConversationVersions {
        guard !Task.isCancelled, nativeVersionsTarget == target, let nativeStore else { throw CancellationError() }
        let history = try await NativeConversationVersions.load(database: nativeStore, for: target)
        guard !Task.isCancelled, nativeVersionsTarget == target, self.nativeStore === nativeStore else {
            throw CancellationError()
        }
        return history
    }

    private func isConversationSaveCurrent(_ target: ComposerTarget) -> Bool {
        conversationSaveTarget == target && savableConversationTarget == target
            && currentLeafID(for: target).map { Data($0.utf8) } == conversationSaveLeafID.map { Data($0.utf8) }
    }

    private func currentLeafID(for target: ComposerTarget) -> String? {
        guard state.conversationBranchesSupported, let bot = activeBot,
              bot.threadId.utf8.elementsEqual(target.threadId.utf8) else { return nil }
        return bot.activeLeafId
    }

    private func invalidateConversationSave() {
        guard let target = conversationSaveTarget, !isConversationSaveCurrent(target) else { return }
        conversationSaveTarget = nil
        conversationSaveTask?.cancel()
        #if os(macOS)
        conversationSavePanel?.cancel(nil)
        #endif
    }

    public func saveThisConversation(_ format: NativeConversationTranscriptExport.Format) {
        guard !isExporting, let target = savableConversationTarget else { return }
        conversationSaveTarget = target
        conversationSaveLeafID = currentLeafID(for: target)
        isExporting = true
        fleetActionErrorMessage = nil
        conversationSaveTask = Task { [weak self] in
            guard let self else { return }
            await self.saveConversation(target, format: format)
        }
    }

    private func saveConversation(_ target: ComposerTarget, format: NativeConversationTranscriptExport.Format) async {
        defer {
            conversationSaveTarget = nil
            conversationSaveLeafID = nil
            conversationSaveTask = nil
            isExporting = false
        }
        guard !Task.isCancelled, isConversationSaveCurrent(target) else { return }
        do {
            let file: TranscriptExport
            if target.address.host == .nativeThisMac, let nativeStore {
                file = try await NativeConversationTranscriptExport.export(database: nativeStore, for: target, format: format)
            } else if let client = transcriptHarness(for: target) {
                file = try await client.exportConversation(
                    for: target, botName: activeBot?.name, expectedLeafID: conversationSaveLeafID, format: format
                )
            } else {
                throw NativeConversationTranscriptExport.ExportError.unavailable
            }
            guard !Task.isCancelled, isConversationSaveCurrent(target) else { return }
            let type: UTType = format == .json ? .json : Self.markdownType
            guard try await save(file.data, name: file.filename, type: type, forConversation: target) else { return }
            if isConversationSaveCurrent(target) { fleetActionNotice = "Conversation saved." }
        } catch {
            guard !Task.isCancelled, isConversationSaveCurrent(target) else { return }
            if let error = error as? NativeConversationTranscriptExport.ExportError {
                fleetActionErrorMessage = error.errorDescription
            } else if error is CocoaError {
                fleetActionErrorMessage = "The file couldn’t be written.\u{00A0} Choose a writable location and try again."
            } else {
                fleetActionErrorMessage = "Couldn’t save this conversation."
            }
        }
    }

    /// Whether File's exports can run now.  Both read what this computer
    /// holds, every bot and every conversation.  The harness answers both
    /// routes; the native engine, which answers This Mac when the harness is
    /// uninstalled (BF-2705), has the conversations export of its own
    /// (BF-2730), so this row is on there too.
    public var canExportFiles: Bool {
        (client != nil || nativeChat != nil) && status.isConnected && !isExporting
    }

    /// Whether File › Export Bots… can run now.  The playbook is the
    /// harness's own document, so this row needs a harness where the
    /// conversations export does not.
    public var canExportPlaybook: Bool {
        (client != nil || nativeStore != nil) && status.isConnected && !isExporting
    }

    /// File › Export Bots…: every bot as one playbook, saved where the panel
    /// says.  Cancelling the panel saves nothing and says nothing.
    ///
    /// The harness answers with its own document;  the native engine's store
    /// is read here instead, in the same shape and byte for byte (BF-2730),
    /// so a reader of the file cannot tell which route wrote it.
    public func exportBots() async {
        guard canExportPlaybook else { return }
        isExporting = true
        defer { isExporting = false }
        fleetActionErrorMessage = nil
        do {
            let playbook: MacFileExports.Playbook
            // The bots whose record could not be read are not in the file,
            // and the notice names them rather than losing them quietly.
            var skippedBotNames: [String] = []
            if let client {
                playbook = try await client.exportPlaybook()
            } else if let nativeStore {
                let document = try await MacNativePlaybookExport.playbook(database: nativeStore)
                skippedBotNames = document.skippedBots
                playbook = MacFileExports.Playbook(
                    name: document.name,
                    members: document.members,
                    markdown: document.markdown
                )
            } else {
                return
            }
            guard try await save(Data(playbook.markdown.utf8), name: playbook.fileName, type: Self.markdownType) else { return }
            fleetActionNotice = MacFileExports.savedNotice(
                botCount: playbook.members,
                skippedBotNames: skippedBotNames
            )
        } catch is CancellationError {
        } catch {
            fleetActionErrorMessage = "Exporting bots failed: \(error.localizedDescription)"
        }
    }

    /// File › Export All Conversations…: every conversation on the host as
    /// one JSON file, saved where the panel says.
    ///
    /// The harness answers it; the native engine's own store is read here
    /// instead, in the same file shape (BF-2730), so a reader of the file
    /// does not have to know which route wrote it.
    public func exportAllConversations() async {
        guard canExportFiles else { return }
        isExporting = true
        defer { isExporting = false }
        fleetActionErrorMessage = nil
        do {
            let conversations: MacFileExports.Conversations
            if let client {
                conversations = try await client.exportConversations()
            } else if nativeChat != nil {
                conversations = try await exportConversationsFromNativeStore()
            } else {
                return
            }
            guard try await save(conversations.file, name: conversations.fileName, type: .json) else { return }
            fleetActionNotice = MacFileExports.savedNotice(
                conversationCount: conversations.conversationCount,
                skippedBotNames: conversations.skippedBotNames
            )
        } catch is CancellationError {
        } catch {
            fleetActionErrorMessage = "Exporting conversations failed: \(error.localizedDescription)"
        }
    }

    /// Reads the complete native store in the harness's file shape.
    private func exportConversationsFromNativeStore() async throws -> MacFileExports.Conversations {
        guard let store = nativeStore else { throw MacFileExportError.unreadableAnswer }
        return try await MacNativeConversationExport.conversations(database: store)
    }

    /// Markdown as a file type.  `UTType.markdown` itself is newer than the
    /// systems this app runs on.
    private static let markdownType = UTType(filenameExtension: "md") ?? .plainText

    /// Asks where to save `contents` and writes it there, as a sheet on the
    /// window while the window is on screen and as a panel of its own
    /// otherwise.  False when the panel was cancelled, which is not a failure.
    private func save(
        _ contents: Data, name: String, type: UTType, forConversation target: ComposerTarget? = nil
    ) async throws -> Bool {
        #if os(macOS)
        if let target, Task.isCancelled || !isConversationSaveCurrent(target) { return false }
        let panel = NSSavePanel()
        if target != nil { conversationSavePanel = panel }
        defer {
            if conversationSavePanel === panel { conversationSavePanel = nil }
        }
        panel.nameFieldStringValue = name
        panel.allowedContentTypes = [type]
        panel.canCreateDirectories = true
        // The window stays registered after it is closed (BF-2497 keeps the
        // app running), so its presence is not proof a sheet would be seen.
        let asSheet = MacFileExports.presentsAsSheet(
            windowPresent: mainWindow != nil,
            windowVisible: mainWindow?.isVisible == true,
            windowMiniaturized: mainWindow?.isMiniaturized == true
        )
        let response: NSApplication.ModalResponse = await withCheckedContinuation { continuation in
            if asSheet, let mainWindow {
                panel.beginSheetModal(for: mainWindow) { continuation.resume(returning: $0) }
            } else {
                panel.begin { continuation.resume(returning: $0) }
            }
        }
        guard response == .OK, let url = panel.url else { return false }
        if let target, Task.isCancelled || !isConversationSaveCurrent(target) { return false }
        try contents.write(to: url, options: .atomic)
        return true
        #else
        return false
        #endif
    }

    /// Capture the destination before any preview. Switching a host or
    /// replacing the connection cannot retarget an open import or its undo.
    struct TeamImportTarget: Identifiable {
        let id: UUID
        let route: MacWindowRoute
        let client: CompanionClient
        let connectionGeneration: UUID
    }

    @Published var teamImportTarget: TeamImportTarget?

    /// Whether the window shows a harness the team routes live on.  The
    /// preview route is a harness route, so the harness-free native engine
    /// has no team import route to call and this row stays off there.
    var canUseTeamRoutes: Bool {
        client != nil && !isNativeConnection && status.isConnected
    }

    var canImportBots: Bool { canUseTeamRoutes && teamImportTarget == nil && !isPresentingNewRoom }

    func presentTeamImport() {
        guard canImportBots, let client else { return }
        teamImportTarget = TeamImportTarget(
            id: UUID(), route: shownHost, client: client, connectionGeneration: connectionGeneration
        )
    }

    func canUseTeamImportTarget(_ target: TeamImportTarget) -> Bool {
        teamImportTarget?.id == target.id && canUseTeamRoutes
            && connectionGeneration == target.connectionGeneration && shownHost == target.route
    }

    // An explicit Undo can resume after reconnecting to the original host.
    // It still gets a generation fence so it cannot continue after a switch.
    func teamImportUndoTarget(for original: TeamImportTarget) -> TeamImportTarget? {
        guard teamImportTarget?.id == original.id, canUseTeamRoutes, shownHost == original.route,
              let client, let originalURL = original.client.connection.baseURL,
              client.connection.baseURL == originalURL else { return nil }
        return TeamImportTarget(
            id: original.id, route: shownHost, client: client, connectionGeneration: connectionGeneration
        )
    }

    func applyTeamImportUndo(_ step: MacTeamImport.UndoStep, bot: Bot?, on target: TeamImportTarget) {
        guard canUseTeamImportTarget(target) else { return }
        if let bot { state.apply(.bot(bot)) }
        if case .deleteRoom(let id) = step { state.apply(.roomDeleted(groupId: id)) }
    }

    /// True while the sheet that makes a room is open.  File › New Room…
    /// opens it, and the window owns the sheet.
    @Published public var isPresentingNewRoom = false
    @Published var newBotSection: MacBotSectionTarget?

    public var canCreateRoom: Bool { status.isConnected && (nativeChat != nil || client != nil) }

    /// Creates and selects a room on the host open when the sheet submits.
    @discardableResult
    public func createRoom(_ request: MacNewRoomForm.Submission) async throws -> Room {
        guard canCreateRoom else { throw MacNewRoomForm.Error.disconnected }
        let generation = connectionGeneration
        let room: Room
        if let nativeChat {
            room = try await nativeChat.createRoom(request)
        } else if let client {
            room = try await client.createRoom(
                name: request.name,
                memberIds: request.memberIds,
                cwd: request.cwd,
                bulletin: request.bulletin,
                defaultResponder: request.defaultResponder
            )
        } else {
            throw MacNewRoomForm.Error.disconnected
        }
        guard connectionGeneration == generation, !Task.isCancelled else { throw CancellationError() }
        state.apply(.room(room))
        // A room shows its own conversation, not one a bot was showing.
        selectedThreadId = nil
        selection = .room(room.id)
        syncViewedThreadPin()
        fleetActionErrorMessage = nil
        return room
    }

    // MARK: - Routines

    @Published private var routineList = MacRoutineList()
    /// True while the routine list is open.
    @Published public var isPresentingRoutines = false
    /// The routine the editor sheet is editing.
    @Published var routineEditor: MacRoutineEditorTarget?

    var routineListTarget: MacRoutineList.Target? {
        guard status.isConnected else { return nil }
        let source: MacRoutineList.Target.Source
        if shownHost == .thisMac, isNativeConnection, nativeStore != nil {
            source = .native
        } else if harnessClient != nil {
            source = .harness
        } else {
            return nil
        }
        return .init(route: shownHost, generation: connectionGeneration, source: source)
    }

    var canListRoutines: Bool { routineListTarget != nil }
    var canManageRoutines: Bool { routineListTarget?.source == .harness }
    var displayedRoutineList: MacRoutineList {
        routineList.target == routineListTarget ? routineList : MacRoutineList()
    }

    /// The computer a routine that is not on a cloud desktop runs on, named
    /// the way the window names the host it shows.  A routine read from a
    /// server runs on that server's own setup, not on this Mac.
    public var routineHostLabel: String { shownHost.endpointLabel(thisMacLabel: "This Mac") }

    /// Whether a routine may run on a bot's cloud desktop, decided the way
    /// the phone decides it.  `nil` until it has been read.
    @Published public private(set) var routineRunAvailability: RoutineRunAvailability?

    /// Reads whether the harness has a cloud desktop a routine can run on.
    func loadRoutineRunAvailability(for expected: MacRoutineList.Target? = nil) async {
        guard let target = routineListTarget, expected == nil || expected == target,
              let client = harnessClient else { return }
        do {
            async let config = client.config()
            async let instances = client.instances()
            let availability = try await RoutineRunAvailability(config: config, instances: instances)
            //  The answer belongs to the host the request went to;  a window
            //  that moved while it was in flight must not adopt it.
            guard !Task.isCancelled, routineListTarget == target else { return }
            routineRunAvailability = availability
        } catch {
            guard !Task.isCancelled, routineListTarget == target else { return }
            routineRunAvailability = nil
        }
    }

    func presentRoutines() {
        guard canListRoutines else { return }
        isPresentingRoutines = true
    }

    func presentNewRoutine(on target: MacRoutineList.Target) {
        guard target.source == .harness, routineListTarget == target else { return }
        routineEditor = MacRoutineEditorTarget(connection: target, routine: nil)
    }

    func presentRoutineEditor(_ routine: Routine, on target: MacRoutineList.Target) {
        guard (try? routineWriter(for: target, routine: routine)) != nil else { return }
        routineEditor = MacRoutineEditorTarget(connection: target, routine: routine)
    }

    /// Reads the routines of the host the window shows.
    func loadRoutines(for target: MacRoutineList.Target) async {
        guard !Task.isCancelled, routineListTarget == target else { return }
        let request = routineList.begin(for: target)
        var runs: [RoutineRun] = []
        let result: MacRoutineList.Result
        do {
            let rows: MacRoutineList.Rows
            switch target.source {
            case .native:
                guard let store = nativeStore else { throw MacRoutineActionError.connectionChanged }
                rows = .saved(try await MacSavedRoutineDefinition.read(from: store))
            case .harness:
                guard let client = harnessClient else { throw MacRoutineActionError.connectionChanged }
                let snapshot = try await client.hostedRoutines()
                rows = .scheduled(snapshot.routines)
                runs = snapshot.runs
            }
            try Task.checkCancellation()
            result = .loaded(rows)
        } catch {
            result = Task.isCancelled || error is CancellationError ? .cancelled : .failed(error.localizedDescription)
        }
        routineList.finish(request, current: routineListTarget, result: result, runs: runs)
    }

    func cancelSelectedRoutineRun(_ run: RoutineRun, on target: MacRoutineList.Target) async throws {
        let client = try routineWriter(for: target)
        guard routineList.canCancel(run, on: target) else {
            throw APIError.transport("The run changed.\u{00A0} Refresh the history and check its status.")
        }
        do {
            _ = try await client.cancelSelectedRoutineRun(run)
        } catch {
            // A lost response can follow a successful stop.  Refresh without repeating it.
            if routineListTarget == target { await loadRoutines(for: target) }
            throw error
        }
        try confirmRoutineConnection(target)
        await loadRoutines(for: target)
        try confirmRoutineConnection(target)
    }

    func acknowledgeRoutineRun(_ run: RoutineRun, on target: MacRoutineList.Target) async throws {
        let client = try routineWriter(for: target)
        guard routineList.canAcknowledge(run, on: target) else {
            throw APIError.transport("The run changed.\u{00A0} Refresh the history and check its status.")
        }
        let receipt = try await client.acknowledgeHostedRoutineRun(run)
        try confirmRoutineConnection(target)
        guard routineList.recordAcknowledgement(receipt, for: run, on: target) else {
            throw APIError.transport("The run list changed.\u{00A0} Refresh to confirm the result.")
        }
    }

    /// Makes a routine, or saves the changes to one.
    func saveRoutine(_ input: RoutineInput, target: MacRoutineEditorTarget) async throws {
        let client = try routineWriter(for: target.connection)
        let saved: Routine
        if let id = target.routine?.id {
            saved = try await client.updateRoutine(id: id, input: input)
        } else {
            saved = try await client.createRoutine(input)
        }
        //  The answer is the sheet's host's;  a window that moved while the
        //  save was in flight must not put it into another host's list.
        try confirmRoutineConnection(target.connection)
        applyRoutine(saved, on: target.connection)
    }

    /// Pauses a routine, or lets it run again.
    func setRoutineEnabled(_ routine: Routine, enabled: Bool, on target: MacRoutineList.Target) async throws {
        let client = try routineWriter(for: target, routine: routine)
        let saved = try await client.setRoutineEnabled(id: routine.id, enabled: enabled)
        try confirmRoutineConnection(target)
        applyRoutine(saved, on: target)
    }

    /// Deletes a routine.  Its past run receipts stay in the harness.
    func deleteRoutine(_ routine: Routine, on target: MacRoutineList.Target) async throws {
        let client = try routineWriter(for: target, routine: routine)
        try await client.deleteRoutine(id: routine.id)
        try confirmRoutineConnection(target)
        routineList.updateScheduled(for: target) { $0.removeAll { $0.id == routine.id } }
    }

    /// Starts a routine now, without waiting for its schedule.
    func runRoutineNow(_ routine: Routine, on target: MacRoutineList.Target) async throws {
        let client = try routineWriter(for: target, routine: routine)
        _ = try await client.runRoutine(id: routine.id)
        try confirmRoutineConnection(target)
    }

    private func applyRoutine(_ routine: Routine, on target: MacRoutineList.Target) {
        routineList.updateScheduled(for: target) { rows in
            if let index = rows.firstIndex(where: { $0.id == routine.id }) {
                rows[index] = routine
            } else {
                rows.append(routine)
            }
        }
    }

    private func confirmRoutineConnection(_ target: MacRoutineList.Target) throws {
        try Task.checkCancellation()
        guard routineListTarget == target else { throw MacRoutineActionError.connectionChanged }
    }

    private func routineWriter(for target: MacRoutineList.Target, routine: Routine? = nil) throws -> CompanionClient {
        try confirmRoutineConnection(target)
        guard target.source == .harness, let client = harnessClient else { throw MacRoutineActionError.unavailable }
        if let routine {
            guard routineList.target == target, case let .scheduled(rows) = routineList.rows,
                  rows.contains(where: { $0.id.utf8.elementsEqual(routine.id.utf8) }) else {
                throw MacRoutineActionError.connectionChanged
            }
        }
        return client
    }

    // MARK: - Resource triggers and webhooks

    var automationPanelTarget: MacAutomationPanelTarget? {
        guard status.isConnected else { return nil }
        return MacAutomationPanelTarget(
            route: shownHost, generation: connectionGeneration,
            hasSelectedNativeStore: isNativeConnection && nativeStore != nil,
            hasHarness: harnessClient != nil
        )
    }

    var resourceTriggerPanelTarget: MacAutomationPanelTarget? {
        guard let target = automationPanelTarget, target.canManage else { return nil }
        return target
    }

    private struct AutomationPanelFailure {
        let target: MacAutomationPanelTarget
        let message: String
    }

    /// The resource triggers of the host the window shows.
    ///
    /// A resource trigger watches one number on that computer and starts a
    /// bot's work when the number crosses the line the person set.  The
    /// harness owns the definitions and the running;  the window reads them,
    /// changes them, pauses them and removes them.
    @Published public private(set) var resourceTriggers: [MacResourceTrigger] = []
    @Published private var resourceTriggerFailure: AutomationPanelFailure?
    /// True while the resource trigger list is open.
    @Published public var isPresentingResourceTriggers = false
    /// The resource trigger the editor sheet is editing.
    @Published var resourceTriggerEditor: MacResourceTriggerEditorTarget?

    @Published private var resourceTriggerRequests = MacAutomationPanelRequests()

    /// Whether the window can ask the harness about resource triggers.  The
    /// native engine has no harness routes, so the row is off there.
    public var canManageResourceTriggers: Bool { resourceTriggerPanelTarget != nil }
    public var isLoadingResourceTriggers: Bool { resourceTriggerRequests.isReading(on: resourceTriggerPanelTarget) }
    public var resourceTriggerActionErrorMessage: String? {
        resourceTriggerFailure?.target == resourceTriggerPanelTarget ? resourceTriggerFailure?.message : nil
    }
    func hasLoadedResourceTriggers(on target: MacAutomationPanelTarget) -> Bool {
        resourceTriggerPanelTarget == target && resourceTriggerRequests.hasLoaded(on: target)
    }

    func presentResourceTriggers() {
        guard canManageResourceTriggers else { return }
        isPresentingResourceTriggers = true
    }

    func presentNewResourceTrigger(on target: MacAutomationPanelTarget) {
        guard resourceTriggerPanelTarget == target, state.bots.contains(where: { $0.hidden != true }) else { return }
        resourceTriggerEditor = MacResourceTriggerEditorTarget(connection: target, trigger: nil)
    }

    func presentResourceTriggerEditor(_ trigger: MacResourceTrigger, on target: MacAutomationPanelTarget) {
        guard !Task.isCancelled, resourceTriggerPanelTarget == target else { return }
        do {
            let current = try requireResourceTriggerHost(target, id: trigger.id)
            resourceTriggerFailure = nil
            resourceTriggerEditor = MacResourceTriggerEditorTarget(connection: target, trigger: current)
        } catch {
            resourceTriggerFailure = AutomationPanelFailure(target: target, message: error.localizedDescription)
        }
    }

    /// Reads the resource triggers of the host the window shows.
    func loadResourceTriggers(on target: MacAutomationPanelTarget) async {
        guard !Task.isCancelled, resourceTriggerPanelTarget == target,
              let read = resourceTriggerRequests.beginRead(on: target) else { return }
        await readResourceTriggers(read)
    }

    private func readResourceTriggers(_ read: MacAutomationPanelRead) async {
        defer { resourceTriggerRequests.finishRead(read) }
        guard !Task.isCancelled, resourceTriggerRequests.canPublish(read, on: resourceTriggerPanelTarget),
              let client = harnessClient else { return }
        resourceTriggerFailure = nil
        do {
            let loaded = try await client.resourceTriggers()
            guard !Task.isCancelled, resourceTriggerRequests.didLoad(read, on: resourceTriggerPanelTarget) else { return }
            resourceTriggers = loaded
        } catch {
            guard !Task.isCancelled, !(error is CancellationError),
                  resourceTriggerRequests.canPublish(read, on: resourceTriggerPanelTarget) else { return }
            resourceTriggerFailure = AutomationPanelFailure(target: read.target, message: error.localizedDescription)
        }
    }

    /// Makes a resource trigger, or saves the changes to one.
    func saveResourceTrigger(_ input: MacResourceTriggerInput, target: MacResourceTriggerEditorTarget) async throws {
        let id = target.trigger?.id
        try await mutateResourceTriggers(on: target.connection, rowID: id, refreshAfterSuccess: true) { client in
            if let id { return try await client.updateResourceTrigger(id: id, input: input) }
            return try await client.createResourceTrigger(input)
        } apply: { saved in
            applyResourceTrigger(saved)
        }
    }

    /// Pauses a resource trigger, or lets it fire again.
    func setResourceTriggerEnabled(_ trigger: MacResourceTrigger, enabled: Bool, on target: MacAutomationPanelTarget) async throws {
        try await mutateResourceTriggers(on: target, rowID: trigger.id) { client in
            try await client.setResourceTriggerEnabled(id: trigger.id, enabled: enabled)
        } apply: { saved in
            applyResourceTrigger(saved)
        }
    }

    /// Deletes a resource trigger.  Its past run receipts stay in the
    /// harness.
    func deleteResourceTrigger(_ trigger: MacResourceTrigger, on target: MacAutomationPanelTarget) async throws {
        try await mutateResourceTriggers(on: target, rowID: trigger.id) { client in
            try await client.deleteResourceTrigger(id: trigger.id)
        } apply: { _ in
            resourceTriggers.removeAll { $0.id.utf8.elementsEqual(trigger.id.utf8) }
        }
    }

    /// Puts a resource trigger the harness answered with into the list on
    /// screen.
    private func applyResourceTrigger(_ trigger: MacResourceTrigger) {
        if let index = resourceTriggers.firstIndex(where: { $0.id.utf8.elementsEqual(trigger.id.utf8) }) {
            resourceTriggers[index] = trigger
        } else {
            resourceTriggers.append(trigger)
        }
    }

    private func mutateResourceTriggers<Value: Sendable>(
        on target: MacAutomationPanelTarget, rowID: String?, refreshAfterSuccess: Bool = false,
        request: (CompanionClient) async throws -> Value, apply: (Value) -> Void
    ) async throws {
        try Task.checkCancellation()
        guard resourceTriggerPanelTarget == target, let client = harnessClient else {
            throw MacResourceTriggerActionError.connectionChanged
        }
        if let rowID { try requireResourceTriggerHost(target, id: rowID) }
        guard let mutation = resourceTriggerRequests.beginMutation(on: target, rowID: rowID) else {
            throw MacResourceTriggerActionError.busy
        }
        var refresh = true
        defer {
            if let read = resourceTriggerRequests.finishMutation(mutation, on: resourceTriggerPanelTarget, refresh: refresh) {
                Task { [weak self] in await self?.readResourceTriggers(read) }
            }
        }
        let value = try await request(client)
        try Task.checkCancellation()
        guard resourceTriggerRequests.canApply(mutation, on: resourceTriggerPanelTarget) else {
            throw MacResourceTriggerActionError.connectionChanged
        }
        let loaded = hasLoadedResourceTriggers(on: target)
        if loaded { apply(value) }
        refresh = refreshAfterSuccess || !loaded
    }

    /// The list on screen belongs to the host it was read from.
    @discardableResult
    private func requireResourceTriggerHost(_ target: MacAutomationPanelTarget, id: String) throws -> MacResourceTrigger {
        try Task.checkCancellation()
        guard resourceTriggerPanelTarget == target else {
            throw MacResourceTriggerActionError.connectionChanged
        }
        guard hasLoadedResourceTriggers(on: target),
              let current = resourceTriggers.first(where: { $0.id.utf8.elementsEqual(id.utf8) }) else {
            throw MacResourceTriggerActionError.rowUnavailable
        }
        return current
    }

    // MARK: - Webhooks

    /// The webhooks of the host the window shows.
    ///
    /// A webhook receives another tool's events and starts a bot's work for
    /// each one.  The harness owns the definitions, the deliveries and the
    /// running;  the window reads them, changes them, pauses them, removes
    /// them and sends a test request.
    @Published public private(set) var webhooks: [MacWebhook] = []
    @Published private(set) var savedWebhooks: [MacSavedWebhookSummary] = []
    /// The deliveries the harness has seen for those webhooks.
    @Published public private(set) var webhookAttempts: [MacWebhookAttempt] = []
    /// Whether the webhook receiver is up, and the base it answers on.
    @Published public private(set) var webhookIngress: MacWebhookIngress?
    @Published private var webhookFailure: AutomationPanelFailure?
    /// True while the webhook list is open.
    @Published public var isPresentingWebhooks = false
    /// The webhook the editor sheet is editing.
    @Published var webhookEditor: MacWebhookEditorTarget?

    @Published private var webhookRequests = MacAutomationPanelRequests()

    var canListWebhooks: Bool { automationPanelTarget != nil }
    public var canManageWebhooks: Bool { automationPanelTarget?.canManage == true }
    public var isLoadingWebhooks: Bool { webhookRequests.isReading(on: automationPanelTarget) }
    public var webhookActionErrorMessage: String? {
        webhookFailure?.target == automationPanelTarget ? webhookFailure?.message : nil
    }
    func hasLoadedWebhooks(on target: MacAutomationPanelTarget) -> Bool {
        automationPanelTarget == target && webhookRequests.hasLoaded(on: target)
    }

    func presentWebhooks() {
        guard canListWebhooks else { return }
        isPresentingWebhooks = true
    }

    func presentWebhookEditor(_ webhook: MacWebhook, on target: MacAutomationPanelTarget) {
        guard !Task.isCancelled, target.canManage, automationPanelTarget == target else { return }
        do {
            let current = try requireWebhookHost(target, id: webhook.id)
            webhookFailure = nil
            webhookEditor = MacWebhookEditorTarget(connection: target, webhook: current)
        } catch {
            webhookFailure = AutomationPanelFailure(target: target, message: error.localizedDescription)
        }
    }

    /// Reads the webhooks of the host the window shows.
    func loadWebhooks(on target: MacAutomationPanelTarget) async {
        guard !Task.isCancelled, automationPanelTarget == target,
              let read = webhookRequests.beginRead(on: target) else { return }
        await readWebhooks(read)
    }

    private func readWebhooks(_ read: MacAutomationPanelRead) async {
        defer { webhookRequests.finishRead(read) }
        guard !Task.isCancelled, webhookRequests.canPublish(read, on: automationPanelTarget) else { return }
        webhookFailure = nil
        do {
            switch read.target.source {
            case .savedWebhooks:
                guard let store = nativeStore else { throw MacWebhookActionError.connectionChanged }
                let loaded = try await store.loadSavedWebhookSummaries()
                guard !Task.isCancelled, webhookRequests.didLoad(read, on: automationPanelTarget) else { return }
                savedWebhooks = loaded
            case .harness:
                guard let client = harnessClient else { throw MacWebhookActionError.connectionChanged }
                let loaded = try await client.webhooks()
                guard !Task.isCancelled, webhookRequests.didLoad(read, on: automationPanelTarget) else { return }
                webhooks = loaded.webhooks
                webhookAttempts = loaded.attempts
                webhookIngress = loaded.ingress
            }
        } catch {
            guard !Task.isCancelled, !(error is CancellationError),
                  webhookRequests.canPublish(read, on: automationPanelTarget) else { return }
            webhookFailure = AutomationPanelFailure(target: read.target, message: error.localizedDescription)
        }
    }

    /// Saves the changes to one webhook.
    func saveWebhook(_ input: MacWebhookInput, target: MacWebhookEditorTarget) async throws {
        let id = target.webhook.id
        try await mutateWebhooks(on: target.connection, rowID: id) { client in
            try await client.updateWebhook(id: id, input: input)
        } apply: { saved in
            applyWebhook(saved)
        }
    }

    /// Pauses a webhook, or lets it run again.
    func setWebhookEnabled(_ webhook: MacWebhook, enabled: Bool, on target: MacAutomationPanelTarget) async throws {
        let current = try requireWebhookHost(target, id: webhook.id)
        //  A webhook the harness has not seen a request from yet waits for
        //  one:  the harness captures the first authenticated request and
        //  shows what arrived before the webhook runs anything.  The
        //  desktop app refuses the same way, and says the same thing.
        if enabled && !current.canBeEnabled {
            throw MacWebhookActionError.waitingForARequest
        }
        try await mutateWebhooks(on: target, rowID: current.id) { client in
            try await client.setWebhookEnabled(id: current.id, enabled: enabled)
        } apply: { saved in
            applyWebhook(saved)
        }
    }

    /// Removes a webhook.  Its delivery log goes with it.
    func deleteWebhook(_ webhook: MacWebhook, on target: MacAutomationPanelTarget) async throws {
        try await mutateWebhooks(on: target, rowID: webhook.id) { client in
            try await client.deleteWebhook(id: webhook.id)
        } apply: { _ in
            webhooks.removeAll { $0.id.utf8.elementsEqual(webhook.id.utf8) }
            webhookAttempts.removeAll { $0.webhookId.utf8.elementsEqual(webhook.id.utf8) }
        }
    }

    /// Sends a test request to one webhook.
    func testWebhook(_ webhook: MacWebhook, on target: MacAutomationPanelTarget) async throws -> MacWebhookTestResult {
        //  The harness keeps the test as a delivery, so the list is read
        //  again to show it.
        return try await mutateWebhooks(on: target, rowID: webhook.id, refreshAfterSuccess: true, request: { client in
            try await client.testWebhook(id: webhook.id)
        })
    }

    /// Puts a webhook the harness answered with into the list on screen.
    private func applyWebhook(_ webhook: MacWebhook) {
        if let index = webhooks.firstIndex(where: { $0.id.utf8.elementsEqual(webhook.id.utf8) }) {
            webhooks[index] = webhook
        } else {
            webhooks.append(webhook)
        }
    }

    @discardableResult
    private func mutateWebhooks<Value: Sendable>(
        on target: MacAutomationPanelTarget, rowID: String, refreshAfterSuccess: Bool = false,
        request: (CompanionClient) async throws -> Value, apply: (Value) -> Void = { _ in }
    ) async throws -> Value {
        try Task.checkCancellation()
        guard target.canManage, automationPanelTarget == target, let client = harnessClient else {
            throw MacWebhookActionError.connectionChanged
        }
        try requireWebhookHost(target, id: rowID)
        guard let mutation = webhookRequests.beginMutation(on: target, rowID: rowID) else {
            throw MacWebhookActionError.busy
        }
        var refresh = true
        defer {
            if let read = webhookRequests.finishMutation(mutation, on: automationPanelTarget, refresh: refresh) {
                Task { [weak self] in await self?.readWebhooks(read) }
            }
        }
        let value = try await request(client)
        try Task.checkCancellation()
        guard webhookRequests.canApply(mutation, on: automationPanelTarget) else {
            throw MacWebhookActionError.connectionChanged
        }
        let loaded = hasLoadedWebhooks(on: target)
        if loaded { apply(value) }
        refresh = refreshAfterSuccess || !loaded
        return value
    }

    /// The list on screen belongs to the host it was read from.
    @discardableResult
    private func requireWebhookHost(_ target: MacAutomationPanelTarget, id: String) throws -> MacWebhook {
        try Task.checkCancellation()
        guard target.canManage, automationPanelTarget == target else {
            throw MacWebhookActionError.connectionChanged
        }
        guard hasLoadedWebhooks(on: target),
              let current = webhooks.first(where: { $0.id.utf8.elementsEqual(id.utf8) }) else {
            throw MacWebhookActionError.rowUnavailable
        }
        return current
    }

    // MARK: - Notifications

    private var notificationSource: MacNotificationSource? {
        guard let source = connectedNotificationSource, let recordID = servers.connectedRecordID else { return nil }
        if case .server(let id, let pinned) = source {
            guard UUID(uuidString: recordID) == id,
                  servers.hosts.contains(where: { $0.id == recordID && $0.hostId == pinned }) else { return nil }
        }
        return source
    }

    func openMacNotification(_ response: MacNotificationResponse) {
        activateMainWindow()
        switch response {
        case .activate:
            notificationPendingOpen.receive(nil)
        case .open(let target):
            if status.isConnected {
                notificationPendingOpen.receive(nil)
                openNotifiedConversation(target)
            } else {
                notificationPendingOpen.receive(target)
            }
        }
    }

    private func completeNotificationOpen(generation: UUID) {
        if let target = notificationPendingOpen.finish(source: notificationSource, generation: generation) {
            openNotifiedConversation(target)
        }
    }

    private func openNotifiedConversation(_ target: MacNotificationOpenTarget) {
        guard status.isConnected, let source = notificationSource,
              let conversation = target.conversation(source: source, bots: state.bots, rooms: state.rooms) else { return }
        waitingThreadPin.clear()
        switch conversation {
        case .bot(let id, let threadID):
            selection = .bot(id)
            selectedThreadId = threadID
        case .room(let id):
            selectedThreadId = nil
            selection = .room(id)
        }
        syncViewedThreadPin()
    }

    /// Turns a harness notify frame into the candidate event the coordinator
    /// evaluates.  Routine progress and normal completions never notify.
    private func handleNotificationFrame(_ notification: NotificationFrame, generation: UUID) {
        guard connectionGeneration == generation else { return }
        let source = notificationSource
        let event = MacCandidateNotificationEvent(notificationFrame: notification)
        guard event.requiresPersonAttention else {
            _ = notificationCoordinator.handleEvent(event)
            return
        }
        Task { @MainActor [weak self] in
            await self?.deliverNotification(event, source: source, generation: generation)
        }
    }

    /// Asks the system for notification permission at the first blocking event,
    /// then delivers the notification.
    private func deliverNotification(
        _ event: MacCandidateNotificationEvent, source: MacNotificationSource?, generation: UUID
    ) async {
        guard connectionGeneration == generation, notificationSource == source else { return }
        if !notificationCoordinator.hasRequestedPermission {
            let granted = await requestNotificationAuthorization()
            notificationCoordinator.applyResolvedPermission(granted)
        }
        guard connectionGeneration == generation, notificationSource == source else { return }
        let decision = notificationCoordinator.handleEvent(event)
        if case .deliver(let payload) = decision {
            MacNotificationCenter.submit(payload, source: source)
        }
    }

    /// Requests notification authorization from the system, once.
    private func requestNotificationAuthorization() async -> Bool {
        if let task = notificationAuthorizationTask {
            return await task.value
        }
        let task = Task<Bool, Never> {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                UNUserNotificationCenter.current().requestAuthorization(
                    options: [.alert, .sound, .badge]
                ) { granted, _ in
                    continuation.resume(returning: granted)
                }
            }
        }
        notificationAuthorizationTask = task
        return await task.value
    }

    private func syncSystemSurfaces(force: Bool = false) {
        let now = Date()
        switch surfaceSyncThrottle.action(for: now, force: force) {
        case .scheduleDeferred:
            scheduleDeferredSystemSurfaceSync()
        case .syncNow:
            // A forced rebuild replaces the pending deferred one:  the
            // surfaces are current, so the deferred rebuild would only
            // repeat it with older state.
            pendingSystemSurfaceSync?.cancel()
            pendingSystemSurfaceSync = nil
            surfaceSyncThrottle.recordSync(at: now)
            performSystemSurfaceSync()
        }
    }

    /// Rebuilds the surfaces once the throttle window has passed, so the last
    /// frame of a burst is never dropped.
    private func scheduleDeferredSystemSurfaceSync() {
        guard pendingSystemSurfaceSync == nil else { return }
        pendingSystemSurfaceSync = Task { @MainActor [weak self] in
            let nanoseconds = UInt64(MacSystemSurfaceSyncPolicy.minimumInterval * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard let self, !Task.isCancelled else { return }
            self.pendingSystemSurfaceSync = nil
            // The deferred rebuild advances the throttle too:  without this
            // the next frame would schedule another rebuild immediately.
            self.surfaceSyncThrottle.recordSync(at: Date())
            self.performSystemSurfaceSync()
        }
    }

    private func performSystemSurfaceSync() {
        notificationCoordinator.activeOnScreenThreadId = activeThreadId
        #if os(macOS)
        menubarController.apply(menubarState)
        NSApplication.shared.dockTile.badgeLabel = unreadSummary.dockBadgeLabel
        #endif
    }

    /// Connects to the local harness.
    ///
    /// A reconnect never clears the deliberate-stop sentinel: the marker is the
    /// only thing keeping the launchd `StartInterval` tick from resurrecting a
    /// harness the operator stopped on purpose.  Only `launch()` clears it.
    public func connect() {
        guard servers.isLoaded, let local = servers.hosts.first(where: \.isLocal) else { return }
        connect(host: local)
    }

    public func connect(host record: HostRecord) {
        let route = MacWindowRoute.route(for: record)
        if route.isServer {
            guard record.hostId != nil, servers.isCurrentRemoteConnection(record) else { return }
            connectServer(record)
            return
        }
        guard let connection = try? record.companionConnection() else {
            notificationPendingOpen.cancel()
            status = .failed("Choose This Mac to connect.")
            return
        }
        self.host = connection.host
        self.port = connection.port
        disconnect()
        let useNative = harnessIsUninstalled
        show(route, record: record, native: useNative)

        // BF-2705: with the Node harness's LaunchAgent gone nothing listens
        // where the client would connect, so This Mac's chat runs on the
        // native engine instead.  Only then: beside an installed harness
        // the native runtime must not answer the harness's bots.
        if useNative {
            connectNative(record: record)
            return
        }

        if didDeliberatelyStopServer {
            // The harness was deliberately stopped in this session, so a
            // reconnect would only hammer a server that is meant to stay down.
            status = .failed("Server was deliberately stopped.\u{00A0} Start the harness to reconnect.")
            return
        }

        status = .connecting

        // Local loopback does not require a bearer token in dev mode
        let client = CompanionClient(connection: connection, token: nil, hostOrigin: record.origin)
        self.client = client
        servers.connectedRecordID = record.id
        connectedNotificationSource = .localHarness
        let generation = connectionGeneration
        notificationPendingOpen.begin(source: notificationSource, generation: generation)

        streamTask = Task { [weak self] in
            await self?.runConnectionLoop(client: client, endpoint: record.origin.url.absoluteString, generation: generation)
        }
    }

    /// Reconnects to the host the window shows: the server it last showed, or
    /// This Mac.
    public func reconnect() {
        guard servers.isLoaded, let target = shownHost.connectionTarget(in: servers.hosts) else { return }
        openWindowConnection(target)
    }

    /// Editing the loopback address updates local controls while a server's
    /// chats are shown. Opening This Mac's chats remains a separate action.
    public func localAddressSaved(_ record: HostRecord) {
        guard record.isLocal, let connection = try? record.companionConnection() else { return }
        if shownHost.isServer {
            host = connection.host
            port = connection.port
        } else {
            connect(host: record)
        }
    }

    private func openWindowConnection(_ target: MacWindowConnectionTarget) {
        switch target {
        case .connect(let record):
            connect(host: record)
        case .unavailableServer(let route, let reason):
            disconnect()
            show(route, record: nil)
            status = .failed(reason)
            syncSystemSurfaces(force: true)
        }
    }

    /// Points the window at a host.  Changing hosts empties the window first:
    /// bots and threads shown for one host must not linger under another's
    /// name while the next one loads.
    private func show(_ route: MacWindowRoute, record: HostRecord?, native: Bool = false) {
        let draftHost: MacComposerHost? = native ? .nativeThisMac : record.flatMap { MacComposerHost(record: $0) }
        if shownHost != route || composerHost != draftHost {
            state = CompanionState()
            selection = nil
            selectedThreadId = nil
            modelWindows = [:]
            instanceDriverKinds = [:]
            modelInstances = []
            localVmStatus = nil
            localVmError = nil
            localVmActionMessage = nil
            remoteVmStatus = nil
            remoteVmError = nil
            remoteVmActionMessage = nil
        }
        composerHost = draftHost
        shownHost = route
    }

    /// Shows a server in the window (BF-2721).
    ///
    /// The route is the owner gate in front of the server, dialed with the
    /// credential the owner enrolled when the server was tested.  It is the
    /// harness API, so the window lists, reads, sends and adds on the server
    /// as it does on This Mac.  `host` and `port` are left on This Mac: the
    /// clients built from them ask the lifecycle and control routes, which
    /// only the harness on This Mac answers.
    private func connectServer(_ record: HostRecord) {
        let route = MacWindowRoute.route(for: record)
        disconnect()
        show(route, record: record)
        status = .connecting
        servers.connectedRecordID = record.id
        if let id = UUID(uuidString: record.id), let pinned = record.hostId {
            connectedNotificationSource = .server(recordID: id, pinnedHostID: pinned)
        }
        let generation = connectionGeneration
        notificationPendingOpen.begin(source: notificationSource, generation: generation)
        streamTask = Task { [weak self] in
            await self?.runServerConnection(record: record, route: route, generation: generation)
        }
    }

    private func runServerConnection(record: HostRecord, route: MacWindowRoute, generation: UUID) async {
        defer { if connectionGeneration == generation { notificationPendingOpen.cancel() } }
        // The keychain can wait for the system, so the credential is read off
        // the synchronous path; a disconnect or a switch to another host
        // while it loads wins.
        let credential = await servers.credential(for: record)
        guard connectionGeneration == generation, !Task.isCancelled else { return }
        guard record.hostId != nil, let credential else {
            servers.connectedRecordID = nil
            status = .failed(MacServerWindowPolicy.credentialMissing(name: record.name))
            syncSystemSurfaces(force: true)
            return
        }
        guard let connection = try? record.companionConnection() else {
            servers.connectedRecordID = nil
            status = .failed(MacServerWindowPolicy.addressInvalid(name: record.name))
            syncSystemSurfaces(force: true)
            return
        }
        let client = CompanionClient(connection: connection, token: nil, gateCredential: credential)
        self.client = client
        await runConnectionLoop(client: client, endpoint: route.endpointLabel(thisMacLabel: record.origin.url.absoluteString),
                                generation: generation, route: route, authenticatedHost: record)
    }

    /// Called once when the desktop app is deliberately launched.
    ///
    /// The launch clears the deliberate-stop sentinel so the launchd wrapper is
    /// allowed to start or supervise the harness again.
    public func launch() {
        guard !hasLaunched else { return }
        hasLaunched = true
        launchRoutePending = true
        _ = try? policyStore.clearStoppedMarker(for: .appLaunch)
        // The native companion listener starts with the app when the
        // setting is on; off by default, so this is a no-op today.
        //
        // The lifecycle settings are read before the listener starts, so the
        // desktop-launch gate the listener's server is built with is the
        // grant the owner actually stored.  A listener that opened its socket
        // first would answer `403` to the phone's "Open on Mac" until the
        // next settings round-trip, which reads as a broken button rather
        // than as a setting that has not been read yet.
        Task { @MainActor [weak self] in
            await self?.refreshLifecycleSettings()
            self?.refreshStartupPolicy()
            //  launchd is asked at launch and not only from the connection's
            //  callback:  a harness that is down never hydrates, so the start
            //  control would otherwise stay unofferable in the one case it
            //  exists for.
            await self?.refreshInstalledServerState()
            await self?.companionListener.applyLaunch()
        }
        let generation = connectionGeneration
        Task { [weak self] in
            guard let self else { return }
            let startupChoice = MacWindowStartupChoice(
                storedValue: UserDefaults.standard.string(forKey: MacWindowStartupChoice.defaultsKey)
                    ?? MacWindowStartupChoice.currentPlacement.storedValue
            )
            var started = false
            await MacLocalConnectionBootstrap.run(
                loadHosts: {
                    await self.servers.load()
                    return self.servers.isLoaded ? self.servers.hosts : nil
                },
                isCurrent: { self.connectionGeneration == generation && !self.didDeliberatelyStopServer },
                select: {
                    MacWindowRoute.launchTarget(hosts: $0, placement: self.servers.placement, startup: startupChoice)
                },
                open: { target in
                    // Preserve a launch click only for the selected baseline connection.
                    var launchOpen = self.notificationPendingOpen
                    self.openWindowConnection(target)
                    if case .connecting = self.status {
                        launchOpen.begin(source: self.notificationSource, generation: self.connectionGeneration)
                    } else {
                        launchOpen.cancel()
                    }
                    self.notificationPendingOpen = launchOpen
                    started = true
                }
            )
            if !started, self.connectionGeneration == generation { self.notificationPendingOpen.cancel() }
            self.launchRoutePending = false
        }
    }

    /// Phones read which placement this Mac runs off its advertisement, so
    /// the listener is told whenever the applied one changes. The selection a
    /// session starts with is nobody's choice: it is the default until the
    /// saved servers have been read, and that read publishes the real one.
    private func tellTheListenerThePlacement() {
        servers.$placement
            .dropFirst()
            .sink { [weak self] settings in
                let mode = settings.applied.mode
                Task { await self?.companionListener.setPlacement(mode) }
            }
            .store(in: &placementTelling)
    }

    /// Turns the native companion listener on or off from Settings.  The
    /// setting is written before the listener moves, and a refusal is shown
    /// on the same line the other lifecycle toggles use.
    public func setCompanionListenerEnabled(_ enabled: Bool) async {
        do {
            try await companionListener.setEnabled(enabled)
            companionListenerEnabled = companionListener.isEnabled
            lifecycleErrorMessage = nil
        } catch {
            companionListenerEnabled = companionListener.isEnabled
            lifecycleErrorMessage = "The companion listener setting could not be saved: \(error.localizedDescription)"
        }
        await refreshNativeBusyState()
    }

    // MARK: - Native Engine Composition (drain counters + graceful stop)

    /// Reads the current native busy snapshot for the server-bridge session
    /// state: engine turns from the listener graph's coordinator and
    /// supervised processes from the session-owned supervisor.  Zero while
    /// the listener has never started.
    public func refreshNativeBusyState() async {
        let engineTurns = await nativeRuntimeBox.runtime?.activeEngineTurnCount() ?? 0
        let processes = await nativeProcessSupervisor.activeProcessCount()
        nativeBusy = MacNativeBusySnapshot(engineTurns: engineTurns, supervisedProcesses: processes)
    }

    /// Reads the snapshot without publishing it, for the drain path.
    private func readNativeBusySnapshot() async -> MacNativeBusySnapshot {
        let engineTurns = await nativeRuntimeBox.runtime?.activeEngineTurnCount() ?? 0
        let processes = await nativeProcessSupervisor.activeProcessCount()
        return MacNativeBusySnapshot(engineTurns: engineTurns, supervisedProcesses: processes)
    }

    /// Bounded graceful drain of the native runtime for app termination.
    ///
    /// Fences admission first so the bounded wait converges, waits for the
    /// in-flight native turns and processes to settle, then runs the
    /// terminal runtime shutdown which stops what remains and flushes the
    /// stores.  Both phases are bounded: quit replies and proceeds even if a
    /// cancelled engine task never exits, because a hung quit is worse than
    /// a shutdown that finishes behind it.  A listener that never started
    /// drains trivially.  This never runs on window close: a persisted
    /// window close keeps the listener up, and the terminal shutdown would
    /// make a later listener start fail.
    public func drainNativeEnginesForTermination(
        deadlineMs: Double = MacNativeComposition.drainDeadlineMs,
        pollMs: Double = MacNativeComposition.drainPollMs,
        shutdownAckTimeoutMs: Double = MacNativeComposition.shutdownAckTimeoutMs
    ) async -> MacNativeDrainResult {
        guard let macRuntime = nativeRuntimeBox.runtime else {
            let result = MacNativeDrainResult(settledCleanly: true)
            nativeDrainSummary = result.summary
            return result
        }
        // Fence first: no new wait dispatches while the bounded wait runs,
        // so the counters it watches can actually reach zero.  In-flight
        // engine turns keep running until they settle or are stopped below.
        // This is the right layer for this composition: the app dispatches
        // native turns through the wait queue, which this shutdown fences,
        // and through the chat window, fenced by dropping `nativeChat` so a
        // later message is refused; supervised processes stop through the
        // engine cancellations the terminal shutdown below performs.
        nativeChat = nil
        nativeStore = nil
        let queue = nativeRuntimeHost.current?.macSendQueue
        clearNativeSendQueue()
        await queue?.beginStopping()
        await macRuntime.runtime.shutdown()
        var result = await MacNativeGracefulDrain.drain(
            deadlineMs: deadlineMs,
            pollMs: pollMs,
            readSnapshot: { [weak self] in await self?.readNativeBusySnapshot() ?? MacNativeBusySnapshot() }
        )
        // The terminal phase runs detached and only acknowledged: awaiting
        // it directly would hang quit past the bounded window when a
        // cancelled engine task never exits.
        let shutdownAck = MacNativeShutdownAck()
        let runtime = macRuntime
        Task.detached(priority: .utility) {
            do {
                try await runtime.shutdownAndDrain()
                await queue?.stop()
                await shutdownAck.acknowledge(success: true)
            } catch {
                NSLog("Native runtime shutdown failed: %@", error.localizedDescription)
                await shutdownAck.acknowledge(success: false)
            }
        }
        let ackedCleanly = await MacNativeGracefulDrain.waitUntil(
            deadlineMs: shutdownAckTimeoutMs,
            pollMs: pollMs,
            condition: { await shutdownAck.isAcknowledged }
        )
        let shutdownSucceeded = await shutdownAck.didSucceed
        result.didShutDownRuntime = ackedCleanly && shutdownSucceeded
        if !ackedCleanly {
            NSLog("Native runtime shutdown did not answer before quitting; proceeding with termination.")
        }
        await refreshNativeBusyState()
        nativeDrainSummary = result.summary
        return result
    }

    /// Observes the close of the app's main window.
    ///
    /// The observer is bound to the main window instance rather than to every
    /// `NSWindow`, so closing the Settings panel never applies the quit policy.
    public func registerMainWindow(_ window: NSWindow) {
        // SwiftUI can recreate the window, so the previous observers are
        // dropped rather than left pointing at a window that no longer
        // exists.
        for observer in mainWindowObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        mainWindowObservers.removeAll()
        mainWindow = window

        mainWindowObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                MainActor.assumeIsolated {
                    if let self, let window, self.mainWindow === window { self.mainWindow = nil }
                }
                Task { @MainActor [weak self] in
                    await self?.handleWindowClose()
                    self?.updateMainWindowFocusState()
                }
            }
        )

        // The notification coordinator only suppresses a banner for the
        // thread on screen while the app is actually in front, so the
        // window's visibility and the app's focus both have to be tracked.
        let windowNotifications: [Notification.Name] = [
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification
        ]
        for name in windowNotifications {
            mainWindowObservers.append(
                NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        self?.updateMainWindowFocusState()
                    }
                }
            )
        }
        let applicationNotifications: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
            NSApplication.didUnhideNotification
        ]
        for name in applicationNotifications {
            mainWindowObservers.append(
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in
                        self?.updateMainWindowFocusState()
                    }
                }
            )
        }
        updateMainWindowFocusState()
    }

    var canReturnFromRoutineList: Bool {
        guard isPresentingRoutines, routineEditor == nil,
              let sheet = mainWindow?.attachedSheet, NSApp.keyWindow === sheet,
              sheet.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        return (sheet.firstResponder as? NSTextView)?.hasMarkedText() != true
    }

    var canUseMainWindowKeyboardShortcuts: Bool {
        guard let mainWindow, NSApp.keyWindow === mainWindow,
              mainWindow.attachedSheet == nil, NSApp.modalWindow == nil else { return false }
        return (mainWindow.firstResponder as? NSTextView)?.hasMarkedText() != true
    }

    /// Keeps the coordinator's on-screen flag in step with the window.
    ///
    /// The Electron app suppresses a desktop banner whenever the app has
    /// focus, because the chat on screen already shows the card.  The Mac
    /// only suppresses it for the thread actually on screen, so it needs
    /// both facts:  the window is on screen, and the app is active.
    private func updateMainWindowFocusState() {
        #if os(macOS)
        let window = mainWindow
        let windowIsVisible = (window?.isVisible ?? false) && !(window?.isMiniaturized ?? false)
        let applicationIsActive = NSApplication.shared.isActive
        notificationCoordinator.isMainWindowVisibleAndFocused = MacMainWindowFocus.isVisibleAndFocused(
            windowIsVisible: windowIsVisible,
            applicationIsActive: applicationIsActive
        )
        #endif
    }

    public func disconnect() {
        connectionGeneration = UUID()
        resetAvatarCache()
        state.hydrateJobs([])
        invalidateConversationSave()
        skillReview = nil
        reconcileComposerSelection()
        applySidebarPreferences(MacSidebarPreferences())
        busySendDefault = nil
        busySendConfigLoaded = false
        routineRunAvailability = nil
        //  The list on screen belongs to the host being left;  a window that
        //  comes back on another host must not show that fleet's routines.
        routineList = MacRoutineList()
        // The hosted queue IDs belong to the connection being left.
        state.pendingQueued.removeAll()
        state.consumedQueueIds.removeAll()
        //  The trigger list belongs to the host being left as well;  a window
        //  that comes back on another host must not show that fleet's
        //  triggers, or offer to change them.
        resourceTriggers = []
        resourceTriggerFailure = nil
        resourceTriggerRequests = MacAutomationPanelRequests()
        resourceTriggerEditor = nil
        //  The webhook list belongs to the host being left as well;  a
        //  window that comes back on another host must not show that
        //  fleet's webhooks, or offer to change them.
        webhooks = []
        savedWebhooks = []
        webhookAttempts = []
        webhookIngress = nil
        webhookFailure = nil
        webhookRequests = MacAutomationPanelRequests()
        webhookEditor = nil
        notificationPendingOpen.cancel()
        connectedNotificationSource = nil
        loadingOlderTranscripts.removeAll()
        olderTranscriptErrors.removeAll()
        transcriptCardReplies.removeAll()
        historicalImageCache.removeAll()
        isSending = false
        isCreatingThread = false
        isCreatingBot = false
        isDeletingBot = false
        isAskingSideQuestion = false
        sideConversation = nil
        botToDelete = nil
        streamTask?.cancel()
        streamTask = nil
        client = nil
        // A native turn the window stops reading is cancelled, as when the
        // window goes away: nothing would fold its reply in.
        nativeChat = nil
        nativeStore = nil
        clearNativeSendQueue()
        isNativeConnection = false
        for turn in nativeTurns.values { turn.cancel() }
        nativeTurns.removeAll()
        nativePresetCards.removeAll()
        // These reads belonged to the previous connection.  Keep loaded
        // pages and let the next hydration restart any interrupted read.
        for task in viewedThreadLoads.values { task.cancel() }
        viewedThreadLoads.removeAll()
        if !state.loadingThread.isEmpty { state.loadingThread.removeAll() }
        servers.connectedRecordID = nil
        status = .disconnected
        syncSystemSurfaces(force: true)
    }

    /// `route` is the host being shown; `MacWindowConnectionPlan` says what
    /// that changes (BF-2721).
    private func runConnectionLoop(
        client: CompanionClient, endpoint: String, generation: UUID, route: MacWindowRoute = .thisMac,
        authenticatedHost: HostRecord? = nil
    ) async {
        defer { if connectionGeneration == generation { notificationPendingOpen.cancel() } }
        let plan = MacWindowConnectionPlan(route: route)
        while !Task.isCancelled && connectionGeneration == generation {
            do {
                // The roster snapshot and the lifecycle settings are fetched once
                // per successful connection.  Fetching the settings on the
                // connect path as well would double the request count on every
                // reconnect, which is exactly when the harness is least able to
                // serve it.
                try await MacHarnessConnectionCycle.connect(
                    fetchFleet: { try await client.fleet() },
                    hydrate: { [weak self] fleet in
                        guard let self, self.connectionGeneration == generation, !Task.isCancelled else { return }
                        if let authenticatedHost { self.servers.recordHostContact(authenticatedHost) }
                        self.state.hydrate(fleet)
                        self.reconcileVisibleBot()
                    },
                    refreshLifecycleSettings: { [weak self] in
                        guard let self, self.connectionGeneration == generation, !Task.isCancelled else { return }
                        // These reads address the harness on This Mac whatever
                        // host is shown, so they run on every route (BF-2721).
                        await self.refreshLifecycleSettings()
                        // The policy read is a couple of file stats and
                        // rides here;  the status read can take the harness
                        // tens of seconds, so it runs detached rather than
                        // holding the connection's hydration for it.
                        self.refreshStartupPolicy()
                        Task { [weak self, generation] in
                            guard let self, self.connectionGeneration == generation, !Task.isCancelled else { return }
                            await self.refreshControlStatus()
                            await self.refreshLocalVmStatus()
                            await self.refreshRemoteVmStatus()
                        }
                    }
                )
                guard connectionGeneration == generation, !Task.isCancelled else { return }
                self.status = .connected(endpoint: endpoint)
                self.completeNotificationOpen(generation: generation)
                self.reconnectAttempt = 0
                self.syncViewedThreadPin()
                self.syncSystemSurfaces(force: true)
                // The order of the sidebar's sections belongs to the harness,
                // so the window reads it once it is connected.
                await self.refreshSidebarSectionOrder()

                let stream = try client.events(since: state.cursor, screens: plan.wantsScreenFrames)
                for try await frame in stream {
                    if Task.isCancelled || connectionGeneration != generation { break }
                    if let authenticatedHost { servers.recordHostContact(authenticatedHost, minimumInterval: 30) }
                    self.state.apply(frame)
                    if case .bot(let updated) = frame.frame, updated.hidden == true,
                       self.selectedBotId?.utf8.elementsEqual(updated.id.utf8) == true {
                        self.reconcileVisibleBot()
                    }
                    if case let .messagePatch(threadId, message) = frame.frame,
                       let card = message.card, !card.isPending, let requestId = card.requestId {
                        self.transcriptCardReplies.removeValue(forKey: TranscriptCardReplyKey(
                            threadId: threadId, requestId: requestId
                        ))
                    }
                    if case let .notify(notification) = frame.frame {
                        self.handleNotificationFrame(notification, generation: generation)
                    }
                    if let threadKey = self.activeThreadId,
                       let streaming = self.state.streaming[threadKey] {
                        self.transcriptEngine.updateStreamingText(streaming, messageId: "streaming:\(threadKey)")
                    }
                    self.syncSystemSurfaces()
                }
                guard !Task.isCancelled, connectionGeneration == generation else { break }
                notificationPendingOpen.begin(source: notificationSource, generation: generation)
                status = .connecting
            } catch {
                if Task.isCancelled || connectionGeneration != generation { break }
                if let terminal = plan.terminalFailure(after: error) {
                    // Asking again changes nothing for this failure, so the
                    // window says what happened and stops.
                    self.client = nil
                    servers.connectedRecordID = nil
                    status = .failed(terminal)
                    syncSystemSurfaces(force: true)
                    break
                }
                reconnectAttempt += 1
                let baseBackoff = min(Double(reconnectAttempt) * 1.5, 10.0)
                let jitter = Double.random(in: -0.2...0.2) * baseBackoff
                let backoff = max(1.0, baseBackoff + jitter)
                notificationPendingOpen.begin(source: notificationSource, generation: generation)
                status = .failed(plan.retryMessage(in: Int(backoff)))
                syncSystemSurfaces(force: true)
                try? await Task.sleep(nanoseconds: UInt64(backoff * 1_000_000_000))
            }
        }
    }

    // MARK: - Native chat (BF-2705)

    /// What the status pill names while the chat runs on the native engine.
    static let nativeEndpointLabel = "native engine on this Mac"

    /// Every LaunchAgent label the Node harness has been installed under:
    /// today's, and the one from before the 2026-09-22 bundle-id migration
    /// that older installs and `scripts/botfleet-server-start.sh` still use.
    static let harnessAgentLabels = [MacStartupPolicyStore.serverAgentLabel, "com.jay.botfleet-server"]

    /// Whether the Node harness is gone from This Mac: launchd reported its
    /// LaunchAgent not installed, and no plist remains under any label it
    /// has used.  Only then may the native runtime answer its bots.
    private var harnessIsUninstalled: Bool {
        guard installedServerState == .notInstalled else { return false }
        return !Self.harnessAgentLabels.contains { label in
            FileManager.default.fileExists(atPath: startupPolicyStore.launchAgentPlist(label: label).path)
        }
    }

    private func connectNative(record: HostRecord) {
        isNativeConnection = true
        status = .connecting
        servers.connectedRecordID = record.id
        connectedNotificationSource = .nativeMac
        let generation = connectionGeneration
        let host = nativeRuntimeHost
        notificationPendingOpen.begin(source: notificationSource, generation: generation)
        streamTask = Task { [weak self] in
            guard let (queue, events, profiles, roomSettings) = await self?.runNativeConnection(host: host, generation: generation)
            else { return }
            let profileTask = Task { [weak self] in
                for await profile in profiles {
                    guard let self, self.observesNativeQueue(queue, generation: generation) else { return }
                    self.state.apply(nativeBotProfile: profile)
                    if profile.organization != nil {
                        self.reconcileVisibleBot()
                        self.syncSystemSurfaces(force: true)
                    }
                }
            }
            let roomSettingsTask = Task { [weak self] in
                for await room in roomSettings {
                    guard let self, self.observesNativeQueue(queue, generation: generation) else { return }
                    self.foldNativeRoomSettings(room)
                    self.syncSystemSurfaces(force: true)
                }
            }
            defer {
                profileTask.cancel()
                roomSettingsTask.cancel()
            }
            for await event in events {
                guard let self, self.observesNativeQueue(queue, generation: generation) else { return }
                switch event {
                case .changed:
                    await self.refreshNativeQueue(queue, generation: generation)
                case .started(let entry):
                    self.nativeQueuedTurns[Data(entry.threadId.utf8)] = entry
                case .frame(let frame):
                    self.foldNativeQueueFrame(frame)
                }
            }
        }
    }

    /// Opens the shared runtime and hydrates the window from the native store.
    /// Queued turns and saved profile changes arrive on separate streams.
    private func runNativeConnection(
        host: NativeMacRuntimeHost, generation: UUID
    ) async -> (NativeMacSendQueue, AsyncStream<NativeMacSendQueue.Event>, AsyncStream<NativeBotProfile>, AsyncStream<Room>)? {
        defer { if connectionGeneration == generation { notificationPendingOpen.cancel() } }
        let chat: NativeDesktopChat
        let store: DatabaseService
        let queue: NativeMacSendQueue
        let queueEvents: AsyncStream<NativeMacSendQueue.Event>
        let profiles: AsyncStream<NativeBotProfile>
        let roomSettings: AsyncStream<Room>
        let start: NativeDesktopChatStart
        do {
            // Opening creates the store's directory and opens SQLite, so it
            // runs off the main actor rather than holding the window.
            let opened = try await Task.detached { try host.open() }.value
            store = opened.database
            queue = opened.macSendQueue
            queueEvents = await queue.events()
            profiles = await store.nativeBotProfileChanges()
            roomSettings = await store.nativeRoomSettingsChanges()
            chat = NativeDesktopChat(opened: opened)
            start = try await chat.start()
        } catch {
            guard !Task.isCancelled, connectionGeneration == generation else { return nil }
            // Not native after all: a later installed-state read may try
            // again instead of finding a native connection with no chat.
            isNativeConnection = false
            status = .failed("The native store could not be read: \(error.localizedDescription)")
            syncSystemSurfaces(force: true)
            return nil
        }
        guard !Task.isCancelled, connectionGeneration == generation else { return nil }
        if let loadFailure = start.registration.loadFailure {
            NSLog("BF-2705: stored bots could not be loaded for native registration: %@", loadFailure)
        }
        for skip in start.cutoverSkipped {
            NSLog("BF-2705: bot %@ stays off the native engine: %@", skip.botId, skip.reason)
        }
        for skip in start.snapshot.skipped {
            switch skip.subject {
            case .bot:
                NSLog("BF-2705: bot %@ is not shown: %@", skip.botId, skip.reason)
            case .room:
                NSLog("BF-2705: room %@ is not shown: %@", skip.botId, skip.reason)
            }
        }
        nativeStore = store
        nativeChat = chat
        nativeSendQueue = queue
        applySidebarPreferences(nativeSidebarPreferences.load())
        state.hydrate(start.snapshot.fleet)
        reconcileVisibleBot()
        await refreshNativeQueue(queue, generation: generation, start: true)
        guard observesNativeQueue(queue, generation: generation) else { return nil }
        status = .connected(endpoint: Self.nativeEndpointLabel)
        completeNotificationOpen(generation: generation)
        reconnectAttempt = 0
        syncViewedThreadPin()
        syncSystemSurfaces(force: true)
        return (queue, queueEvents, profiles, roomSettings)
    }

    private func foldNativeRoomSettings(_ update: Room) {
        guard let index = state.rooms.firstIndex(where: {
            $0.id.utf8.elementsEqual(update.id.utf8) && $0.threadId.utf8.elementsEqual(update.threadId.utf8)
                && $0.supportsScopedMessagePins == true
        }) else { return }
        state.rooms[index].name = update.name
        state.rooms[index].memberIds = update.memberIds
        state.rooms[index].defaultResponder = update.defaultResponder
        state.rooms[index].bulletin = update.bulletin
        state.rooms[index].section = update.section
        state.rooms[index].pinnedMessageId = update.pinnedMessageId
    }

    private func observesNativeQueue(_ queue: NativeMacSendQueue, generation: UUID) -> Bool {
        !Task.isCancelled && isNativeConnection && connectionGeneration == generation && nativeSendQueue === queue
    }

    private func clearNativeSendQueue() {
        nativeSendQueue = nil
        nativeQueueRows.removeAll()
        nativeQueueReadFailed = false
        for entry in nativeQueuedTurns.values { state.clearStream(entry.threadId) }
        nativeQueuedTurns.removeAll()
        nativeQueueActions.removeAll()
        nativeQueueError = nil
        nativeQueueReadID = UUID()
    }

    private func refreshNativeQueue(_ queue: NativeMacSendQueue, generation: UUID, start: Bool = false) async {
        guard observesNativeQueue(queue, generation: generation) else { return }
        let readID = UUID()
        nativeQueueReadID = readID
        do {
            if start { try await queue.start() }
            let rows = try await queue.pending()
            guard observesNativeQueue(queue, generation: generation), readID == nativeQueueReadID else { return }
            nativeQueueRows = rows
            nativeQueueReadFailed = false
        } catch {
            guard observesNativeQueue(queue, generation: generation), readID == nativeQueueReadID else { return }
            nativeQueueReadFailed = true
        }
    }

    private func foldNativeQueueFrame(_ frame: Frame) {
        // The queue announces each turn before producing frames for that thread.
        let threadId: String
        switch frame {
        case .message(let thread, _), .messagePatch(let thread, _), .thread(let thread, _):
            threadId = thread
        case .runtime(let event):
            threadId = event.threadId
        default:
            return
        }
        let threadKey = Data(threadId.utf8)
        guard let entry = nativeQueuedTurns[threadKey] else { return }
        let ownsThread = ownsNativeQueueThread(threadId, botId: entry.botId)
        if ownsThread { state.apply(frame) }
        if case .runtime(let event) = frame {
            switch event.type {
            case "turn.completed", "turn.failed", "turn.aborted":
                nativeQueuedTurns[threadKey] = nil
            default:
                break
            }
        }
        guard ownsThread else { return }
        if activeThreadId?.utf8.elementsEqual(threadId.utf8) == true, let streaming = state.streaming[threadId] {
            transcriptEngine.updateStreamingText(streaming, messageId: "streaming:\(threadId)")
        }
        syncSystemSurfaces()
    }

    private func nativeQueueBotID(for target: ComposerTarget) -> String? {
        guard status.isConnected, target.address.host == .nativeThisMac, composerTarget == target, nativeSendQueue != nil,
              case .bot(let botId) = target.destination, ownsNativeQueueThread(target.threadId, botId: botId)
        else { return nil }
        return botId
    }

    private func ownsNativeQueueThread(_ threadId: String, botId: String) -> Bool {
        guard let bot = state.bot(botId), bot.id.utf8.elementsEqual(botId.utf8) else { return false }
        return bot.threadId.utf8.elementsEqual(threadId.utf8)
            || (bot.tasks ?? []).contains { $0.threadId.utf8.elementsEqual(threadId.utf8) }
    }

    /// One queue scan for the whole sidebar, independent of the selected
    /// conversation.  A failed read or host switch removes the old snapshot.
    var nativeQueueSidebarSummaries: [Data: NativeMacQueueSidebarSummary] {
        guard shownHost == .thisMac, status.isConnected, isNativeConnection,
              nativeSendQueue != nil, !nativeQueueReadFailed else { return [:] }
        let owners = state.bots.map { bot in
            NativeMacQueueSidebarSummary.Owner(
                botId: bot.id,
                threadIds: [bot.threadId] + (bot.tasks ?? []).map(\.threadId)
            )
        }
        return NativeMacQueueSidebarSummary.byBot(
            owners: owners, rows: nativeQueueRows, activeTurns: Array(nativeQueuedTurns.values)
        )
    }

    func shouldQueueNativeComposer(for target: ComposerTarget) -> Bool {
        guard let botId = nativeQueueBotID(for: target), !isNativeComposerArchived else { return false }
        if activeNativeTurnThreadId != nil { return true }
        if nativeQueuedTurns.values.contains(where: { $0.botId.utf8.elementsEqual(botId.utf8) }) { return true }
        if let attempt = nativeQueueAttempts[target.address],
           let current = composerSubmission(for: target), current.matchesDraft(of: attempt.submission) { return true }
        return nativeQueueRows.contains { row in
            row.botId.utf8.elementsEqual(botId.utf8) && (row.state == .waiting || row.state == .claimed)
        }
    }

    func nativeQueuedSends(for target: ComposerTarget) -> [NativeMacQueuedSend] {
        guard let botId = nativeQueueBotID(for: target), !nativeQueueReadFailed else { return [] }
        return nativeQueueRows.filter {
            $0.botId.utf8.elementsEqual(botId.utf8) && $0.threadId.utf8.elementsEqual(target.threadId.utf8)
        }
    }

    func nativeQueueUnavailable(for target: ComposerTarget) -> Bool {
        nativeQueueBotID(for: target) != nil && nativeQueueReadFailed
    }

    func nativeQueueErrorMessage(for target: ComposerTarget) -> String? {
        guard composerTarget == target, let (failedTarget, message) = nativeQueueError,
              failedTarget == target else { return nil }
        return message
    }

    func reloadNativeQueue(for target: ComposerTarget) async {
        guard nativeQueueBotID(for: target) != nil, let queue = nativeSendQueue else { return }
        await refreshNativeQueue(queue, generation: target.generation, start: true)
    }

    func nativeQueueActionInFlight(_ entry: NativeMacQueuedSend, for target: ComposerTarget) -> NativeQueueAction? {
        nativeQueueActions[NativeQueueRowTarget(entry, conversation: target)]
    }

    enum NativeQueueAction {
        case cancel, retry, dismiss, edit

        func permits(_ entry: NativeMacQueuedSend) -> Bool {
            switch self {
            case .cancel: return entry.state == .waiting || entry.state == .blocked
            case .retry: return entry.state == .blocked
            case .dismiss: return entry.state == .interrupted
            case .edit: return entry.state == .waiting
            }
        }
    }

    func performNativeQueueAction(_ action: NativeQueueAction, entry: NativeMacQueuedSend, for target: ComposerTarget) async {
        let key = NativeQueueRowTarget(entry, conversation: target)
        guard let queue = nativeSendQueue, let botId = nativeQueueBotID(for: target),
              let row = nativeQueuedSends(for: target).first(where: { Data($0.id.utf8) == key.row }),
              row.submissionID == entry.submissionID, row.state == entry.state, action.permits(row),
              !Task.isCancelled, nativeQueueActions[key] == nil else { return }
        nativeQueueActions[key] = action
        defer { nativeQueueActions[key] = nil }
        nativeQueueError = nil
        do {
            let changed: Bool
            switch action {
            case .cancel:
                changed = try await queue.cancel(botId: botId, threadId: target.threadId, id: row.id)
            case .retry:
                changed = try await queue.retry(botId: botId, threadId: target.threadId, id: row.id)
            case .dismiss:
                changed = try await queue.acknowledge(botId: botId, threadId: target.threadId, id: row.id)
            case .edit:
                // Edits use the captured revision and text in editNativeQueueEntry.
                return
            }
            guard observesNativeQueue(queue, generation: target.generation) else { return }
            if !changed, composerTarget == target {
                nativeQueueError = (target, "This queued message changed before the action could finish.")
            }
        } catch {
            guard observesNativeQueue(queue, generation: target.generation) else { return }
            if composerTarget == target { nativeQueueError = (target, error.localizedDescription) }
        }
        await refreshNativeQueue(queue, generation: target.generation)
    }

    func isNativeQueueEditCurrent(_ entry: NativeMacQueuedSend, for target: ComposerTarget) -> Bool {
        guard !isNativeComposerArchived, entry.state == .waiting else { return false }
        return nativeQueuedSends(for: target).contains {
            $0.state == .waiting && $0.id.utf8.elementsEqual(entry.id.utf8)
                && $0.submissionID == entry.submissionID && $0.revision == entry.revision
        }
    }

    /// The queue owns the revision check and mutation. This window owns
    /// only the exact waiting entry it displayed and the proposed text.
    func editNativeQueueEntry(_ entry: NativeMacQueuedSend, text: String, for target: ComposerTarget) async throws -> Bool {
        let key = NativeQueueRowTarget(entry, conversation: target)
        guard !Task.isCancelled, let queue = nativeSendQueue,
              isNativeQueueEditCurrent(entry, for: target), nativeQueueActions[key] == nil else { return false }
        nativeQueueActions[key] = .edit
        defer { nativeQueueActions[key] = nil }
        let result: Result<Bool, Error>
        do {
            result = .success(try await queue.edit(entry, text: text))
        } catch {
            result = .failure(error)
        }
        guard observesNativeQueue(queue, generation: target.generation), composerTarget == target else { return false }
        await refreshNativeQueue(queue, generation: target.generation)
        guard observesNativeQueue(queue, generation: target.generation), composerTarget == target else { return false }
        return try result.get()
    }

    private var activeNativeTurnThreadId: String? {
        guard nativeChat != nil else { return nil }
        if let room = activeRoom {
            return nativeTurns[room.threadId] == nil ? nil : room.threadId
        }
        guard let bot = activeBot else { return nil }
        return nativeTurns.keys.first { MacThreadList.lists($0, of: bot) }
    }

    public var canSubmitMessage: Bool {
        status.isConnected && !isSending && !isNativeComposerArchived
            && (activeNativeTurnThreadId == nil || composerTarget.flatMap { nativeQueueBotID(for: $0) } != nil)
            && composerTarget.map { !composerDrafts.hasSendInFlight(to: $0) } != false
    }

    var isNativeComposerArchived: Bool {
        guard let target = composerTarget, target.address.host == .nativeThisMac,
              case .bot(let id) = target.destination, let bot = state.bot(id),
              bot.id.utf8.elementsEqual(id.utf8) else { return false }
        return MacThreadArchive.isArchived(threadId: target.threadId, of: bot)
    }

    private func isCurrentSend(_ submission: MacComposerSubmission) -> Bool {
        status.isConnected && !isNativeComposerArchived && !Task.isCancelled
            && composerDrafts.isCurrent(submission, whileCurrent: composerTarget)
    }

    private func requireNativeWritableThread(_ target: ComposerTarget, chat: NativeDesktopChat) async throws {
        if case .bot(let botId) = target.destination {
            try await chat.requireWritableThread(botId: botId, threadId: target.threadId)
        }
    }

    public var hasActiveTurnOnScreen: Bool {
        activeStreamingText != nil || activeThreadId.map {
            nativeTurns[$0] != nil || nativeQueuedTurns[Data($0.utf8)] != nil
        } == true
    }

    private func enqueueNativeSend(_ submission: MacComposerSubmission) async -> Bool {
        let target = submission.target
        guard let queue = nativeSendQueue, let botId = nativeQueueBotID(for: target),
              isCurrentSend(submission) else { return false }
        let attempt: NativeQueueAttempt
        if let previous = nativeQueueAttempts[target.address], submission.matchesDraft(of: previous.submission) {
            attempt = previous
        } else {
            attempt = NativeQueueAttempt(id: UUID(), submission: submission)
            nativeQueueAttempts[target.address] = attempt
        }
        nativeQueueError = nil
        do {
            let row = try await queue.enqueue(
                botId: botId, threadId: target.threadId, text: submission.text,
                attachments: submission.attachments, submissionID: attempt.id
            )
            let acceptedText = submission.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard row.submissionID == attempt.id, row.botId.utf8.elementsEqual(botId.utf8),
                  row.threadId.utf8.elementsEqual(target.threadId.utf8), row.text.utf8.elementsEqual(acceptedText.utf8),
                  row.attachmentCount == submission.attachments.count else {
                if observesNativeQueue(queue, generation: target.generation), composerTarget == target {
                    nativeQueueError = (target, "This Mac couldn’t confirm the queued message.\u{00A0} Your draft is still here.")
                }
                return false
            }
            if nativeQueueAttempts[target.address]?.id == attempt.id { nativeQueueAttempts[target.address] = nil }
            composerDrafts.didSend(submission)
            if observesNativeQueue(queue, generation: target.generation), composerTarget == target {
                fleetActionErrorMessage = nil
            }
            await refreshNativeQueue(queue, generation: target.generation)
            return true
        } catch {
            if observesNativeQueue(queue, generation: target.generation), composerTarget == target {
                nativeQueueError = (target, error.localizedDescription)
            }
            return false
        }
    }

    private struct NativeBackupSend {
        let choice: NativeMacModelBackup
        let navigationRevision: UUID
    }

    func availableNativeBackupChoices(for submission: MacComposerSubmission) -> [NativeMacModelBackup] {
        guard canSubmitMessage, !isNativeComposerBusy(for: submission.target) else { return [] }
        return nativeBackupChoices(for: submission)
    }

    private func nativeBackupChoices(for submission: MacComposerSubmission) -> [NativeMacModelBackup] {
        let target = submission.target
        guard shownHost == .thisMac, isNativeConnection, nativeChat != nil,
              status.isConnected, target.address.host == .nativeThisMac, composerTarget == target,
              !isNativeComposerArchived,
              submission.matchesDraft(of: composerDrafts.submission(to: target)),
              case .bot(let botId) = target.destination, let bot = activeBot, !bot.isOff,
              bot.id.utf8.elementsEqual(botId.utf8), bot.threadId.utf8.elementsEqual(target.threadId.utf8),
              submission.attachments.isEmpty, uncertainNativeAttachmentSends[target.address] == nil,
              !MacNewConversationCommand.matches(submission.text, for: target),
              MacConversationSkillReview.command(in: submission.text) == nil else { return [] }
        let text = submission.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.lowercased() != SideQuestionCommand.word,
              SideQuestionCommand.question(in: text) == nil else { return [] }
        if text.contains("<attached-") {
            let attachments = ChatAttachments.split(text)
            guard attachments.images.isEmpty, attachments.files.isEmpty else { return [] }
        }
        return NativeMacModelBackup.choices(for: bot, threadID: target.threadId)
    }

    private func isNativeComposerBusy(for target: ComposerTarget) -> Bool {
        activeBot?.busy == true || activeNativeTurnThreadId != nil || hasActiveTurnOnScreen
            || shouldQueueNativeComposer(for: target)
    }

    private func reportNativeBackupSendFailure(_ reason: String) -> Bool {
        let message = "Could not send with a backup.\u{00A0} \(reason)"
        if composerTarget != nil {
            nativeBackupSendError = message
        } else {
            fleetActionErrorMessage = message
        }
        return false
    }

    private func canSendNativeBackup(
        _ backup: NativeBackupSend, for submission: MacComposerSubmission, engineBusy: Bool = false
    ) -> Bool {
        guard !Task.isCancelled else { return false }
        guard backup.navigationRevision == composerNavigationRevision,
              nativeBackupChoices(for: submission).contains(backup.choice) else {
            return reportNativeBackupSendFailure("The conversation, draft or available models changed.\u{00A0} Your draft was kept.")
        }
        guard !engineBusy, !isNativeComposerBusy(for: submission.target) else {
            return reportNativeBackupSendFailure("Wait for the current or queued turn to finish.\u{00A0} Your draft was kept.")
        }
        return true
    }

    func sendMessageWithBackup(
        _ submission: MacComposerSubmission, backup: NativeMacModelBackup, navigationRevision: UUID
    ) async -> Bool {
        let backupSend = NativeBackupSend(choice: backup, navigationRevision: navigationRevision)
        guard canSendNativeBackup(backupSend, for: submission) else { return false }
        guard canSubmitMessage, let nativeChat,
              composerDrafts.beginSend(submission, whileCurrent: composerTarget) else {
            return reportNativeBackupSendFailure("Wait for the current send to finish.\u{00A0} Your draft was kept.")
        }
        if nativeBackupSendError != nil { nativeBackupSendError = nil }
        defer { composerDrafts.finishSend(submission) }
        return await sendNative(submission, chat: nativeChat, backup: backupSend)
    }

    /// Runs one message as a native turn and folds its frames into the
    /// window as they come.  Returns once the turn has started; the reply
    /// keeps streaming after that, like a harness reply does.
    private func sendNative(
        _ submission: MacComposerSubmission, chat: NativeDesktopChat, backup: NativeBackupSend? = nil
    ) async -> Bool {
        let target = submission.target
        guard isCurrentSend(submission) else { return false }
        let threadId = target.threadId
        let generation = target.generation
        // Capture the audience at Send, before attachment or transcript I/O.
        let expectedRoom: Room?
        if case .room(let id) = target.destination {
            guard let room = state.rooms.first(where: {
                $0.id.utf8.elementsEqual(id.utf8) && $0.threadId.utf8.elementsEqual(threadId.utf8)
            }) else {
                fleetActionErrorMessage = "The Room is unavailable.\u{00A0} Reopen it to check the members before sending.\u{00A0} Your draft is still here."
                return false
            }
            expectedRoom = room.supportsScopedMessagePins == true ? room : nil
        } else {
            expectedRoom = nil
        }
        isSending = true
        defer {
            if connectionGeneration == generation { isSending = false }
        }

        if backup == nil, let prior = uncertainNativeAttachmentSends[target.address] {
            guard let stored = try? await chat.hasStoredAttachmentPrompt(prior.prompt, threadId: threadId) else {
                composerDrafts.update(target, whileCurrent: composerTarget) {
                    $0.attachmentError = "This Mac couldn’t confirm the prior send.\u{00A0} Your draft is still here."
                }
                return false
            }
            guard isCurrentSend(submission) else { return false }
            uncertainNativeAttachmentSends[target.address] = nil
            if stored {
                composerDrafts.didSend(prior.submission)
                return submission.matchesDraft(of: prior.submission)
            }
            await nativeAttachmentStore.discard(prior.batch)
        }

        let attempt: NativeAttachmentAttempt?
        do {
            try await requireNativeWritableThread(target, chat: chat)
            if let backup {
                let busy = await chat.isBusy(botId: backup.choice.botID)
                guard canSendNativeBackup(backup, for: submission, engineBusy: busy) else { return false }
                attempt = nil
            } else if submission.attachments.isEmpty {
                attempt = nil
            } else {
                guard isCurrentSend(submission) else { return false }
                let batch = try await nativeAttachmentStore.save(submission.attachments)
                let prompt = ChatAttachments.composeMessage(text: submission.text, attachments: batch.attachments)
                attempt = NativeAttachmentAttempt(submission: submission, prompt: prompt, batch: batch)
            }
        } catch {
            if !Task.isCancelled {
                if let backup {
                    guard canSendNativeBackup(backup, for: submission) else { return false }
                    return reportNativeBackupSendFailure(error.localizedDescription)
                }
                composerDrafts.update(target, whileCurrent: composerTarget) { $0.attachmentError = error.localizedDescription }
            }
            return false
        }
        guard isCurrentSend(submission) else {
            if let attempt { await nativeAttachmentStore.discard(attempt.batch) }
            return false
        }
        let prompt = attempt?.prompt ?? submission.text

        let frames: AsyncStream<Frame>
        let roomTurn: NativeDesktopRoomTurn?
        var presetQuestions: NativeMacPresetQuestions?
        do {
            switch target.destination {
            case .bot(let botId):
                let questions = NativeMacPresetQuestions()
                presetQuestions = questions
                frames = try await chat.sendFromMacWindow(
                    botId: botId, threadId: threadId, text: prompt, presetQuestions: questions, backup: backup?.choice
                )
                roomTurn = nil
            case .room(let roomId):
                let round = try await chat.sendFromMacWindow(
                    roomId: roomId, threadId: threadId, text: prompt, expectedRoom: expectedRoom
                )
                frames = round.frames
                roomTurn = round
            }
        } catch {
            await presetQuestions?.close()
            var storedDraft = false
            if let attempt {
                if case .room = target.destination {
                    switch try? await chat.hasStoredAttachmentPrompt(attempt.prompt, threadId: threadId) {
                    case .some(true):
                        storedDraft = true
                        composerDrafts.didSend(submission)
                    case .some(false):
                        await nativeAttachmentStore.discard(attempt.batch)
                    case .none:
                        uncertainNativeAttachmentSends[target.address] = attempt
                    }
                } else {
                    await nativeAttachmentStore.discard(attempt.batch)
                }
            }
            if backup != nil, !Task.isCancelled,
               connectionGeneration != generation || composerTarget != target {
                return reportNativeBackupSendFailure("The conversation changed while starting the message.\u{00A0} Your draft was kept.")
            }
            if case .turnAlreadyActive? = error as? NativeDesktopChatError {
                if backup != nil, connectionGeneration == generation, !Task.isCancelled {
                    return reportNativeBackupSendFailure("Wait for the current turn to finish.\u{00A0} Your draft was kept.")
                }
                if backup == nil, nativeQueueBotID(for: target) != nil {
                    return await enqueueNativeSend(submission)
                }
            }
            guard connectionGeneration == generation, !Task.isCancelled else { return storedDraft }
            // A refused send stores a plain line in the conversation.  Show
            // it here; the status line repeats the same sentence.
            let stored = await chat.settledFrames(threadId: threadId)
            guard connectionGeneration == generation, !Task.isCancelled else { return storedDraft }
            for settled in stored { state.apply(settled) }
            if composerTarget == target {
                if backup != nil { return reportNativeBackupSendFailure(error.localizedDescription) }
                fleetActionErrorMessage = storedDraft
                    ? "The message was saved, but the reply didn’t start.\u{00A0} \(error.localizedDescription)"
                    : "Could not send the message.\u{00A0} \(error.localizedDescription)"
            }
            return storedDraft
        }
        composerDrafts.didSend(submission)
        await observeNativeTurn(frames, in: target, chat: chat, roomTurn: roomTurn, presetQuestions: presetQuestions)
        return true
    }

    private func observeNativeTurn(
        _ frames: AsyncStream<Frame>, in target: ComposerTarget, chat: NativeDesktopChat,
        roomTurn: NativeDesktopRoomTurn? = nil, presetQuestions: NativeMacPresetQuestions?,
        keepAcceptedTurnOnCancellation: Bool = false
    ) async {
        let threadId = target.threadId
        let generation = target.generation
        guard connectionGeneration == generation, keepAcceptedTurnOnCancellation || !Task.isCancelled else {
            await presetQuestions?.close()
            if let roomTurn {
                await roomTurn.cancelAndDrain()
            } else {
                let reader = Task { for await _ in frames {} }
                reader.cancel()
            }
            return
        }
        fleetActionErrorMessage = nil
        let turnId = UUID()
        let questionReader = presetQuestions.map { questions in
            Task { @MainActor [weak self] in
                for await question in questions.updates {
                    guard let self, !Task.isCancelled, self.connectionGeneration == generation,
                          self.nativeTurns[threadId]?.id == turnId else { return }
                    self.nativePresetCards[threadId] = question.map {
                        NativePresetCard(composer: target, turnId: turnId, question: $0)
                    }
                }
            }
        }
        let task = Task { [weak self, presetQuestions] in
            for await frame in frames {
                guard let self, !Task.isCancelled, self.connectionGeneration == generation,
                      self.nativeTurns[threadId]?.id == turnId else { break }
                if case .room(let update) = frame {
                    // A turn only owns activity.  Its snapshot may predate an edit or a replacement.
                    guard var room = self.state.rooms.first(where: {
                        $0.id.utf8.elementsEqual(update.id.utf8) && $0.threadId.utf8.elementsEqual(update.threadId.utf8)
                    }) else { continue }
                    room.working = update.working
                    room.busyBotId = update.busyBotId
                    self.state.apply(.room(room))
                } else {
                    self.state.apply(frame)
                }
                if self.activeThreadId == threadId, let streaming = self.state.streaming[threadId] {
                    self.transcriptEngine.updateStreamingText(streaming, messageId: "streaming:\(threadId)")
                }
                self.syncSystemSurfaces()
            }

            if let questionReader {
                questionReader.cancel()
                if let self, self.connectionGeneration == generation, self.nativeTurns[threadId]?.id == turnId {
                    self.nativePresetCards[threadId] = nil
                }
            }
            await presetQuestions?.close()
            var stoppedRoomFrames: [Frame]?
            if Task.isCancelled, let roomTurn {
                // Keep the composer gated until this exact round releases its speaker.
                await roomTurn.cancelAndDrain()
                guard let self, self.connectionGeneration == generation,
                      self.nativeTurns[threadId]?.id == turnId else { return }
                stoppedRoomFrames = await chat.settledFrames(threadId: threadId)
            }

            guard let self, self.connectionGeneration == generation,
                  self.nativeTurns[threadId]?.id == turnId else { return }
            if let stoppedRoomFrames {
                for frame in stoppedRoomFrames { self.state.apply(frame) }
                if var room = self.state.rooms.first(where: { $0.threadId == threadId }) {
                    room.busyBotId = nil
                    room.working = false
                    self.state.apply(.room(room))
                }
            }
            self.nativeTurns[threadId] = nil
            if stoppedRoomFrames != nil { self.syncSystemSurfaces() }
        }
        nativeTurns[threadId] = NativeTurn(id: turnId, task: task, isRoom: roomTurn != nil, questions: presetQuestions)
    }

    /// Stops the window's reader and clears the partial reply immediately.
    /// A room stays gated until its round finishes provider teardown.
    private func stopNativeTurn(threadId: String) {
        guard let turn = nativeTurns[threadId], !turn.task.isCancelled else { return }
        turn.cancel()
        if !turn.isRoom { nativeTurns[threadId] = nil }
        nativePresetCards[threadId] = nil
        state.clearStream(threadId)
        syncSystemSurfaces()
    }

    @discardableResult
    public func sendMessage(_ text: String) async -> Bool {
        guard let target = composerTarget else { return false }
        return await sendMessage(composerDrafts.textOnlySubmission(text, to: target))
    }

    // MARK: - Attachments

    /// Whether the window can attach a file to the next message.
    func canAttachFiles(for target: ComposerTarget) -> Bool {
        !isCreatingThread && canSubmitMessage && canStageAttachments(for: target)
    }

    private func canStageAttachments(for target: ComposerTarget) -> Bool {
        guard composerTarget == target, status.isConnected, !isNativeComposerArchived else { return false }
        return target.address.host == .nativeThisMac ? nativeChat != nil : harnessClient != nil
    }

    func beginAttachmentImport(to target: ComposerTarget) -> MacComposerAttachmentImport? {
        guard canAttachFiles(for: target) else { return nil }
        return composerDrafts.beginImport(to: target, whileCurrent: composerTarget)
    }

    func finishAttachmentImport(_ ticket: MacComposerAttachmentImport) {
        composerDrafts.finishImport(ticket)
    }

    /// Reads the files the person chose and holds them for the next message.
    ///
    /// A file the chat cannot carry is refused in words,  and the files that
    /// were accepted stay held,  so one bad file does not lose the others.
    func addPendingAttachments(_ urls: [URL], for ticket: MacComposerAttachmentImport) async {
        defer { finishAttachmentImport(ticket) }
        let target = ticket.target
        func current() -> Bool {
            !Task.isCancelled && canStageAttachments(for: target) && composerDrafts.canAcceptImport(ticket, whileCurrent: composerTarget)
        }
        func requireWritable() async throws {
            if target.address.host == .nativeThisMac, let nativeChat {
                try await requireNativeWritableThread(target, chat: nativeChat)
            }
        }
        guard current(), !urls.isEmpty else { return }
        var attachments: [PendingChatAttachment] = []
        var failure: String?
        do {
            try await requireWritable()
        } catch {
            if current() { composerDrafts.update(target, whileCurrent: composerTarget) { $0.attachmentError = error.localizedDescription } }
            return
        }
        for url in urls {
            guard current() else { return }
            do {
                attachments.append(try await MacSelectedAttachment.load(url, copyContext: target.address.attachmentCopyContext))
            } catch {
                failure = "\(url.lastPathComponent) could not be attached.\u{00A0} \(error.localizedDescription)"
            }
        }
        guard current() else { return }
        do {
            try await requireWritable()
        } catch {
            if current() { composerDrafts.update(target, whileCurrent: composerTarget) { $0.attachmentError = error.localizedDescription } }
            return
        }
        guard current() else { return }
        composerDrafts.update(target, whileCurrent: composerTarget) {
            $0.attachments.append(contentsOf: attachments)
            $0.attachmentError = failure
        }
    }

    /// Takes one file off the shelf.
    func removePendingAttachment(_ attachment: PendingChatAttachment, from target: ComposerTarget) {
        composerDrafts.update(target, whileCurrent: composerTarget) {
            $0.attachments.removeAll { $0.id == attachment.id }
        }
    }

    func pendingAttachmentPath(_ attachmentID: UUID, for target: ComposerTarget) -> String? {
        guard composerTarget == target, status.isConnected else { return nil }
        let attachment = composerDrafts[target].attachments.first { $0.id == attachmentID }
        return attachment?.localSource?.path(in: target.address.attachmentCopyContext)
    }

    /// The bytes of one clip of a reply,  fetched from the harness.
    ///
    /// The harness holds the request while the clip is still being made and
    /// answers 425 with a Retry-After,  so the fetch waits the way the
    /// phone's does instead of failing on the first try.
    func voiceClipData(threadId: String, messageId: String, index: Int) async -> Data? {
        guard let client else { return nil }
        var policy = VoiceClipFetchPolicy()
        while true {
            do {
                return try await client.voiceClip(
                    threadId: threadId,
                    messageId: messageId,
                    index: index,
                    device: .mac
                )
            } catch {
                switch policy.decide(statusCode: (error as? APIError)?.statusCode) {
                case let .retry(after):
                    try? await Task.sleep(nanoseconds: UInt64(after * 1_000_000_000))
                case .resume:
                    _ = try? await client.messageVoice(
                        threadId: threadId,
                        messageId: messageId,
                        device: .mac,
                        progressive: true
                    )
                case .fail:
                    return nil
                }
            }
        }
    }

    func isCurrentConversationAttachment(_ file: ConversationAttachment, for target: ComposerTarget) -> Bool {
        guard !Task.isCancelled, composerTarget == target, status.isConnected,
              target.threadId.utf8.elementsEqual(file.threadID.utf8),
              let route = documentFeedbackRoute(for: target) else { return false }
        switch route.destination {
        case .activeBot: return file.isCurrent(in: state, scope: .primary(activeLeafID: route.activeLeafID))
        case .retainedBot, .room: return file.isCurrent(in: state, scope: .roomOrRetained)
        }
    }

    func downloadAttachment(
        _ file: ConversationAttachment, for target: ComposerTarget, progress: ConversationAttachmentProgressHandler? = nil
    ) async throws -> Data {
        guard isCurrentConversationAttachment(file, for: target) else { throw ConversationAttachmentError.unavailable }
        let data: Data
        if target.address.host == .nativeThisMac {
            guard let nativeChat, let stored = try await nativeChat.messageAttachment(
                threadId: target.threadId, messageId: file.messageID, filename: file.filename, progress: progress
            ), file.accepts(data: stored.data, mime: stored.mime) else { throw ConversationAttachmentError.unavailable }
            data = stored.data
        } else {
            guard let client = transcriptHarness(for: target) else { throw ConversationAttachmentError.unavailable }
            data = try await client.conversationAttachment(file, progress: progress)
        }
        try Task.checkCancellation()
        guard isCurrentConversationAttachment(file, for: target) else { throw ConversationAttachmentError.unavailable }
        if target.address.host == .nativeThisMac { progress?(data.count, data.count) }
        return data
    }

    private var recordingTranscript: MacRecordingTranscript?

    private func recordingRow(_ reference: MacSavedRecording, editing: Bool) -> Message? {
        let target = reference.target
        guard composerTarget == target, status.isConnected,
              !editing || (target.address.host == .nativeThisMac && nativeChat != nil)
                || transcriptHarness(for: target) != nil else { return nil }
        if recordingTranscript?.target != target {
            recordingTranscript = MacRecordingTranscript(target: target, state: state)
        }
        return recordingTranscript?.message(for: reference, editing: editing)
    }

    func canEditRecording(_ edit: MacRecordingEdit, visit: UUID) -> Bool {
        guard composerNavigationRevision == visit,
              let row = recordingRow(edit.reference, editing: true) else { return false }
        return edit.matches(target: composerTarget, message: row)
    }

    func checkRecordingEdit(_ edit: MacRecordingEdit, visit: UUID) async throws {
        guard !Task.isCancelled, canEditRecording(edit, visit: visit) else { throw MacRecordingEditChanged() }
        if edit.reference.target.address.host == .nativeThisMac {
            guard let nativeChat else { throw MacRecordingEditChanged() }
            try await nativeChat.checkNativeRecordingEdit(edit, legacyImport: recordingImport)
            guard !Task.isCancelled, canEditRecording(edit, visit: visit) else { throw MacRecordingEditChanged() }
        }
    }

    func saveRecordingEdit(_ edit: MacRecordingEdit, visit: UUID, correction: String, comment: String) async throws {
        let target = edit.reference.target
        let changed = MacRecordingEditChanged()
        guard !Task.isCancelled, canEditRecording(edit, visit: visit) else { throw changed }
        let token = state.hydrationToken
        let review: RecordingReview
        if target.address.host == .nativeThisMac {
            guard let nativeChat else { throw changed }
            review = try await nativeChat.saveNativeRecordingReview(
                edit, correction: correction, comment: comment, legacyImport: recordingImport
            )
        } else {
            guard let client = transcriptHarness(for: target) else { throw changed }
            review = try await client.reviewRecording(edit, correction: correction, comment: comment)
        }
        // Navigation can end the editor visit while the write is in flight.
        // Confirm only against the original host, reducer and recording.
        guard connectionGeneration == target.generation, composerHost == target.address.host,
              MacRecordingTranscript(target: target, state: state)?.message(for: edit.reference, editing: true) != nil,
              state.confirmRecordingEdit(edit, review: review, ifUnchangedSince: token) else { throw changed }
        guard !Task.isCancelled, composerNavigationRevision == visit, composerTarget == target else { throw changed }
    }

    func savedRecordingData(for reference: MacSavedRecording) async -> Data? {
        let target = reference.target
        func current() -> Bool {
            !Task.isCancelled && reference.matches(target: composerTarget, message: recordingRow(reference, editing: false))
        }
        guard current() else { return nil }
        let data: Data?
        if target.address.host == .nativeThisMac {
            guard let nativeChat,
                  let page = try? await nativeChat.transcript(threadId: target.threadId, around: reference.messageID, limit: 1),
                  reference.matches(target: target, message: page.messages.first(where: { $0.id == reference.messageID })),
                  current() else { return nil }
            data = try? await nativeAttachmentStore.recordingData(for: reference)
        } else if let client = transcriptHarness(for: target) {
            data = try? await client.recording(for: reference)
        } else {
            return nil
        }
        return current() ? data : nil
    }

    /// Fetch only an image still named by the exact row on the current host.
    func attachedImageData(at path: String, messageID: String, for target: ComposerTarget) async -> Data? {
        func current() -> Bool {
            guard !Task.isCancelled, composerTarget == target, status.isConnected, ConversationImage.isRouteID(messageID),
                  let row = state.messages[target.threadId]?.first(where: { $0.id.utf8.elementsEqual(messageID.utf8) }),
                  row.kind == .text, row.queued != true, row.queueId != row.id else { return false }
            if target.address.host == .nativeThisMac && row.role != .user { return false }
            return ChatAttachments.split(row.text ?? "").images.contains { $0.utf8.elementsEqual(path.utf8) }
        }
        guard current() else { return nil }
        let data: Data?
        if target.address.host == .nativeThisMac, nativeChat != nil {
            data = try? await nativeAttachmentStore.imageData(at: path)
        } else if let client = transcriptHarness(for: target), let fetch = ConversationImage.attachmentFetchPath(path) {
            data = try? await client.avatar(path: fetch)
        } else {
            return nil
        }
        guard current(), let data, data.count <= ChatAttachments.imageMaxBytes,
              let mime = ChatAttachments.sniffImageMIME(data), ChatAttachments.isDisplayImageMIME(mime) else { return nil }
        return data
    }

    /// Uploads the files the person attached and folds them into the prompt.
    ///
    /// The harness stores the bytes and answers with a disk path,  and the
    /// prompt names that path the way the phone's prompt does.
    private func uploadAttachments(
        _ submission: MacComposerSubmission,
        client: CompanionClient
    ) async throws -> String {
        let attachments = submission.attachments
        let text = submission.text
        guard !attachments.isEmpty else { return text }
        var uploaded: [ChatPromptAttachment] = []
        uploaded.reserveCapacity(attachments.count)
        for item in attachments {
            guard isCurrentSend(submission) else { throw CancellationError() }
            let saved = try await client.uploadChatAttachment(
                data: item.data,
                mime: item.mime,
                filename: item.name
            )
            uploaded.append(ChatPromptAttachment(kind: item.kind, path: saved.path))
        }
        return ChatAttachments.composeMessage(text: text, attachments: uploaded)
    }

    func sendMessage(
        _ submission: MacComposerSubmission,
        busyDelivery: BusySendMode? = nil
    ) async -> Bool {
        let target = submission.target
        let text = submission.text
        let attachments = submission.attachments
        let hasAttachments = !attachments.isEmpty
        guard !MacNewConversationCommand.matches(text, for: target),
              MacConversationSkillReview.command(in: text) == nil,
              canSubmitMessage, isCurrentSend(submission),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || hasAttachments,
              composerDrafts.beginSend(submission, whileCurrent: composerTarget) else { return false }
        if nativeBackupSendError != nil { nativeBackupSendError = nil }
        defer { composerDrafts.finishSend(submission) }
        if target.address.host == .nativeThisMac {
            guard MacWindowConnectionPlan(route: shownHost).allowsNativeChat, let nativeChat else { return false }
            if let botId = nativeQueueBotID(for: target) {
                if busyDelivery == .queue || shouldQueueNativeComposer(for: target) {
                    return await enqueueNativeSend(submission)
                }
                if await nativeChat.isBusy(botId: botId) {
                    return await enqueueNativeSend(submission)
                }
                guard isCurrentSend(submission) else { return false }
                if shouldQueueNativeComposer(for: target) { return await enqueueNativeSend(submission) }
            }
            return await sendNative(submission, chat: nativeChat)
        }
        guard let client = harnessClient else { return false }
        isSending = true
        defer {
            if connectionGeneration == target.generation { isSending = false }
        }

        // An idle harness can switch the bot first.  Keep the original
        // recipient and thread even if the window moves during that request.
        if let route = viewedThreadSendRoute {
            switch route {
            case .readOnly:
                return false
            case .switchThenSend:
                guard await switchThread(target, client: client), isCurrentSend(submission) else { return false }
            case .perContext:
                return await sendToViewedThread(submission, client: client)
            }
        }

        // The files go up first,  so a file the harness refuses never leaves
        // the person waiting on a message that cannot be sent.
        let prompt: String
        do {
            prompt = try await uploadAttachments(submission, client: client)
        } catch is CancellationError {
            return false
        } catch {
            composerDrafts.update(target, whileCurrent: composerTarget) { $0.attachmentError = error.localizedDescription }
            return false
        }
        guard isCurrentSend(submission), !prompt.isEmpty else { return false }

        do {
            let result: SendMessageResult
            let resolvedDelivery: BusySendMode?
            var interruptBotId: String?
            switch target.destination {
            case .bot(let botId):
                let targetBotIsBusy = state.bots.first(where: { $0.id == botId })?.busy == true
                resolvedDelivery = BusySendPolicy.resolveDelivery(
                    explicit: busyDelivery,
                    configured: busySendDefault,
                    isBusy: targetBotIsBusy,
                    isViewingOtherThread: false,
                    configLoaded: busySendConfigLoaded
                )
                result = try await client.send(
                    text: prompt,
                    toBot: botId,
                    threadId: target.threadId,
                    idempotencyKey: UUID().uuidString,
                    busyDelivery: resolvedDelivery?.rawValue
                )
                if BusySendPolicy.shouldInterruptAfterQueuedSend(
                    resolvedDelivery: resolvedDelivery,
                    serverQueued: result.queued == true,
                    isViewingOtherThread: false
                ) {
                    interruptBotId = botId
                }
            case .room(let roomId):
                resolvedDelivery = nil
                result = try await client.send(
                    text: prompt,
                    toRoom: roomId,
                    threadId: target.threadId,
                    idempotencyKey: UUID().uuidString
                )
            }
            composerDrafts.didSend(submission)
            guard connectionGeneration == target.generation else { return true }
            //  The queue entry belongs to the host that answered;  a window
            //  that moved while the send was in flight must not adopt it.
            //  The row keeps the text the person typed and leaves rawText
            //  empty, so an Edit puts back what was typed and the attachment
            //  chips come back beside it rather than inside it.
            rememberQueuedSend(result, threadId: target.threadId, text: text, attachments: attachments)
            if composerTarget == target {
                fleetActionErrorMessage = nil
                if let interruptBotId {
                    try? await client.interrupt(botId: interruptBotId, threadId: target.threadId)
                }
            }
            return true
        } catch {
            guard composerTarget == target, !Task.isCancelled else { return false }
            fleetActionErrorMessage = "Could not send the message.\u{00A0} \(error.localizedDescription)"
            return false
        }
    }

    private func hostedReplyRoom(for target: ComposerTarget) -> Room? {
        guard transcriptHarness(for: target) != nil, case let .room(id) = target.destination,
              let room = activeRoom, room.id.utf8.elementsEqual(id.utf8),
              room.threadId.utf8.elementsEqual(target.threadId.utf8) else { return nil }
        return room
    }

    func hostedReplyIndex(for target: ComposerTarget) -> HostedMessageReply.Index? {
        if canSubmitMessage, let room = hostedReplyRoom(for: target) {
            return HostedMessageReply.Index(room: room, state: state)
        }
        guard let route = hostedReplyRoute(for: target), canWriteHostedReply(to: route.bot) else { return nil }
        return HostedMessageReply.Index(bot: route.bot, state: state)
    }

    func isCurrentHostedReply(_ reply: HostedMessageReply, in target: ComposerTarget) -> Bool {
        if reply.roomID != nil {
            guard canSubmitMessage, let room = hostedReplyRoom(for: target) else { return false }
            return reply.isCurrent(room: room, state: state)
        }
        guard let route = hostedReplyRoute(for: target), canWriteHostedReply(to: route.bot) else { return false }
        return reply.isCurrent(bot: route.bot, state: state)
    }

    func sendHostedReply(
        _ text: String, to reply: HostedMessageReply, in target: ComposerTarget, requestID: String
    ) async throws {
        try Task.checkCancellation()
        if reply.roomID != nil {
            guard let room = hostedReplyRoom(for: target), let client = transcriptHarness(for: target) else {
                throw APIError.status(code: 409, message: nil)
            }
            if reply.wasAccepted(room: room, state: state, requestID: requestID, text: text) { return }
            try reply.requireSendable(room: room, state: state, canWrite: canSubmitMessage)
            isSending = true
            defer { if connectionGeneration == target.generation { isSending = false } }
            _ = try await client.sendReply(text: text, to: reply, requestID: requestID)
            return
        }
        guard let route = hostedReplyRoute(for: target) else {
            throw APIError.status(code: 409, message: nil)
        }
        if reply.wasAccepted(bot: route.bot, state: state, requestID: requestID, text: text) { return }
        try reply.requireSendable(bot: route.bot, state: state, canWrite: canWriteHostedReply(to: route.bot))
        isSending = true
        defer {
            if connectionGeneration == target.generation { isSending = false }
        }
        _ = try await route.client.sendReply(text: text, to: reply, requestID: requestID)
    }

    private func hostedReplyRoute(for target: ComposerTarget) -> (client: CompanionClient, bot: Bot)? {
        guard !Task.isCancelled, let client = transcriptHarness(for: target),
              case let .bot(id) = target.destination, let bot = state.bot(id), bot.id.utf8.elementsEqual(id.utf8),
              bot.threadId.utf8.elementsEqual(target.threadId.utf8) else { return nil }
        return (client, bot)
    }

    private func canWriteHostedReply(to bot: Bot) -> Bool {
        canSubmitMessage && bot.supportsScopedReplies == true
            && !MacThreadArchive.isArchived(threadId: bot.threadId, of: bot)
    }

    private func writableNativeReplyRoom(in target: ComposerTarget) -> Room? {
        guard nativeReplyChat(for: target) != nil, canSubmitMessage, activeNativeTurnThreadId == nil,
              case let .room(id) = target.destination, let room = activeRoom,
              room.id.utf8.elementsEqual(id.utf8), room.threadId.utf8.elementsEqual(target.threadId.utf8),
              room.supportsScopedMessagePins == true, !room.isBotToBot, !room.isWorking, room.busyBotId == nil
        else { return nil }
        return room
    }

    func nativeReplyIndex(for target: ComposerTarget) -> NativeMessageReply.Index? {
        if let room = writableNativeReplyRoom(in: target) {
            return NativeMessageReply.Index(room: room, state: state)
        }
        guard let bot = writableNativeReplyBot(in: target) else { return nil }
        return NativeMessageReply.Index(bot: bot, state: state)
    }

    func isCurrentNativeReply(_ reply: NativeMessageReply, in target: ComposerTarget) -> Bool {
        if let room = writableNativeReplyRoom(in: target) {
            return reply.isCurrent(room: room, state: state)
        }
        guard let bot = writableNativeReplyBot(in: target) else { return false }
        return reply.isCurrent(bot: bot, state: state)
    }

    func sendNativeReply(
        _ text: String, to reply: NativeMessageReply, in target: ComposerTarget, requestID: String
    ) async throws {
        try Task.checkCancellation()
        switch target.destination {
        case .bot(let id):
            guard reply.roomID == nil, reply.botID.utf8.elementsEqual(id.utf8) else {
                throw APIError.status(code: 409, message: nil)
            }
        case .room(let id):
            guard reply.roomID?.utf8.elementsEqual(id.utf8) == true else {
                throw APIError.status(code: 409, message: nil)
            }
        }
        guard reply.threadID.utf8.elementsEqual(target.threadId.utf8), let chat = nativeReplyChat(for: target),
              let request = NativeMacReplyRequest(reply: reply, text: text, requestID: requestID) else {
            throw APIError.status(code: 409, message: nil)
        }

        do {
            let accepted = try await chat.hasStoredNativeMacReply(request)
            try Task.checkCancellation()
            guard let currentChat = nativeReplyChat(for: target) else {
                throw APIError.status(code: 409, message: nil)
            }
            if accepted { return }
            if reply.roomID != nil {
                if activeRoom?.isWorking == true || activeNativeTurnThreadId != nil {
                    throw APIError.status(code: 429, message: nil)
                }
                guard let room = writableNativeReplyRoom(in: target), reply.isCurrent(room: room, state: state) else {
                    throw APIError.status(code: 409, message: nil)
                }
                isSending = true
                defer { if connectionGeneration == target.generation { isSending = false } }
                if let turn = try await currentChat.sendFromMacWindow(roomReply: request, expectedRoom: room) {
                    await observeNativeTurn(
                        turn.frames, in: target, chat: currentChat, roomTurn: turn, presetQuestions: nil,
                        keepAcceptedTurnOnCancellation: true
                    )
                }
                return
            }
            if reply.isWaitingForIdle(in: state) || shouldQueueNativeComposer(for: target) {
                throw APIError.status(code: 429, message: nil)
            }
            guard isCurrentNativeReply(reply, in: target) else {
                throw APIError.status(code: 409, message: nil)
            }

            isSending = true
            defer {
                if connectionGeneration == target.generation { isSending = false }
            }
            let questions = NativeMacPresetQuestions()
            let frames: AsyncStream<Frame>
            do {
                frames = try await currentChat.sendFromMacWindow(reply: request, presetQuestions: questions)
            } catch {
                await questions.close()
                throw error
            }
            // Once admitted, the turn belongs to this connection even if the sheet closes.
            await observeNativeTurn(
                frames, in: target, chat: currentChat, presetQuestions: questions, keepAcceptedTurnOnCancellation: true
            )
        } catch NativeDesktopChatError.turnAlreadyActive, NativeDesktopChatError.runtimeSwitchInProgress {
            throw APIError.status(code: 429, message: nil)
        } catch is NativeDesktopChatError {
            throw APIError.status(code: 409, message: nil)
        }
    }

    private func nativeReplyChat(for target: ComposerTarget) -> NativeDesktopChat? {
        guard !Task.isCancelled, composerTarget == target, target.address.host == .nativeThisMac else { return nil }
        return nativeReactionChat
    }

    private func writableNativeReplyBot(in target: ComposerTarget) -> Bot? {
        guard nativeReplyChat(for: target) != nil, canSubmitMessage,
              case let .bot(id) = target.destination, let bot = state.bot(id), bot.id.utf8.elementsEqual(id.utf8),
              bot.threadId.utf8.elementsEqual(target.threadId.utf8),
              bot.hidden != true, bot.off != true, bot.busy != true, activeNativeTurnThreadId == nil,
              state.streaming[target.threadId]?.isEmpty != false, state.reasoning[target.threadId]?.isEmpty != false,
              !nativeQueueUnavailable(for: target), !shouldQueueNativeComposer(for: target) else { return nil }
        return bot
    }

    /// Records a message the host answered with a 202.
    ///
    /// A busy bot holds the message in its queue and answers 202 with the
    /// queue id of the message it is holding. Without this the window
    /// never hears about the queue, so the conversation the message was sent
    /// to shows no queued line and the person cannot steer it, edit it or
    /// take it back.
    private func rememberQueuedSend(
        _ result: SendMessageResult,
        threadId: String,
        text: String,
        attachments: [PendingChatAttachment]
    ) {
        guard result.queued == true, let queueId = result.queueId, Self.isTranscriptRouteID(queueId),
              result.threadId?.utf8.elementsEqual(threadId.utf8) != false else { return }
        state.rememberPendingQueued(
            threadId: threadId,
            queueId: queueId,
            text: text,
            attachments: attachments
        )
    }

    // MARK: - Conversation Skill Review (BF-2810)

    @Published private(set) var skillReview: MacConversationSkillReview?
    @Published private var skillReviewsInFlight: Set<MacComposerDraftAddress> = []

    var canReviewConversationSkills: Bool {
        guard let target = composerTarget, status.isConnected else { return false }
        if target.address.host != .nativeThisMac, state.conversationBranchesSupported,
           case .bot = target.destination, activeBot?.threadId.utf8.elementsEqual(target.threadId.utf8) != true {
            return false
        }
        switch target.address.host {
        case .nativeThisMac: return nativeChat != nil
        case .thisMac: return harnessClient != nil
        case .server: return canAskSideQuestion
        }
    }

    func presentSkillReview() {
        guard let target = composerTarget else { return }
        presentSkillReview(for: target)
    }

    func presentSkillReview(for target: ComposerTarget) {
        guard skillReview == nil, composerTarget == target, canReviewConversationSkills else { return }
        let messages = MacConversationSkillReview.transcript(for: target, in: state)
        let source: MacConversationSkillReview.Source
        switch target.address.host {
        case .nativeThisMac, .thisMac:
            source = .local(MacConversationSkillReview.recentPrompts(in: messages))
        case .server:
            source = .paired(MacConversationSkillReview.pairedPrompts(in: messages))
        }
        skillReview = MacConversationSkillReview(
            target: target, source: source, activeLeafID: MacConversationSkillReview.activeLeaf(for: target, in: state)
        )
    }

    func dismissSkillReview() {
        skillReview = nil
    }

    func isCurrentSkillReview(_ review: MacConversationSkillReview) -> Bool {
        canReviewConversationSkills && review.isCurrent(
            target: composerTarget, presentedID: skillReview?.id,
            activeLeafID: MacConversationSkillReview.activeLeaf(for: review.target, in: state)
        )
    }

    func canStartPairedSkillReview(_ review: MacConversationSkillReview) -> Bool {
        isCurrentSkillReview(review) && !skillReviewsInFlight.contains(review.target.address)
    }

    private func invalidateSkillReview() {
        if let review = skillReview, !isCurrentSkillReview(review) { dismissSkillReview() }
    }

    /// Ask only about the exact prompts selected in the current review.
    func reviewSkillsOnPairedHost(
        _ review: MacConversationSkillReview, selecting selected: Set<Data>
    ) async throws -> MacConversationSkillReview.PairedSuggestion {
        guard canStartPairedSkillReview(review), !Task.isCancelled, case .server = review.target.address.host,
              case .bot(let botId) = review.target.destination, let client = harnessClient,
              let prompts = review.selectedPairedPrompts(
                  selected, in: MacConversationSkillReview.transcript(for: review.target, in: state)
              ), skillReviewsInFlight.insert(review.target.address).inserted
        else { throw CancellationError() }

        defer { skillReviewsInFlight.remove(review.target.address) }
        let answer = try await client.reviewSelectedSkillPrompts(
            botId: botId, threadId: review.target.threadId, prompts: prompts
        )
        guard isCurrentSkillReview(review), !Task.isCancelled else { throw CancellationError() }
        return MacConversationSkillReview.pairedSuggestion(in: answer)
    }

    // MARK: - Side Question (BF-2769)

    /// The side conversation beside the one on screen.  Its answers are kept
    /// apart from that conversation, so the transcript never changes.
    @Published public private(set) var sideConversation: MacSideConversation?
    /// True while a side question is being answered.
    @Published public private(set) var isAskingSideQuestion: Bool = false

    /// Whether a question can be asked beside the conversation on screen.  The
    /// route belongs to the harness and to a bot's own conversation, so the
    /// native engine and a room cannot answer one.
    public var canAskSideQuestion: Bool {
        guard status.isConnected, client != nil, nativeChat == nil else { return false }
        guard let target = composerTarget, case .bot = target.destination else { return false }
        return true
    }

    /// Asks a question beside the conversation on screen.  The bot answers it
    /// on its own engine and the answer never reaches that conversation.
    @discardableResult
    func askSideQuestion(_ question: String, to target: ComposerTarget) async -> Bool {
        guard composerTarget == target else { return false }
        guard case .bot(let botId) = target.destination else {
            fleetActionErrorMessage = "A side question needs a bot conversation."
            return false
        }
        return await performSideQuestion(
            question,
            botId: botId,
            threadId: target.threadId,
            generation: target.generation
        )
    }

    /// Asks a follow-up in the side conversation already open.  It goes to the
    /// bot and the conversation that one was asked beside, whether or not the
    /// window has moved since.
    @discardableResult
    func askSideQuestionFollowUp(_ question: String) async -> Bool {
        guard let conversation = sideConversation else { return false }
        return await performSideQuestion(
            question,
            botId: conversation.botId,
            threadId: conversation.threadId,
            generation: connectionGeneration
        )
    }

    private func performSideQuestion(
        _ question: String,
        botId: String,
        threadId: String,
        generation: UUID
    ) async -> Bool {
        guard let client, connectionGeneration == generation, !Task.isCancelled, status.isConnected else { return false }
        guard !isAskingSideQuestion else {
            fleetActionErrorMessage = "That side question is still being answered."
            return false
        }
        isAskingSideQuestion = true
        defer {
            if connectionGeneration == generation { isAskingSideQuestion = false }
        }
        // A follow-up belongs to the side conversation already open, and only
        // when it was asked beside this same conversation.
        let open = sideConversation
        let sideId = (open?.botId == botId && open?.threadId == threadId) ? open?.sideId : nil
        do {
            let answer = try await client.askSideQuestion(
                botId: botId,
                threadId: threadId,
                text: question,
                sideId: sideId
            )
            guard connectionGeneration == generation, !Task.isCancelled else { return false }
            // A follow-up is answered from the turns before it; a first
            // question starts a side conversation of its own.
            let earlier = sideConversation?.sideId == answer.sideId ? sideConversation?.turns ?? [] : []
            sideConversation = MacSideConversation(
                sideId: answer.sideId,
                botId: botId,
                threadId: threadId,
                turns: earlier + [
                    SideTurn(role: .user, text: question),
                    SideTurn(role: .bot, text: answer.text),
                ]
            )
            fleetActionErrorMessage = nil
            fleetActionNotice = "Answered beside the conversation."
            return true
        } catch {
            guard connectionGeneration == generation, !Task.isCancelled else { return false }
            fleetActionErrorMessage = "Could not ask that side question.\u{00A0} \(error.localizedDescription)"
            return false
        }
    }

    /// Ends the side conversation and closes its drawer.  Its answers go with
    /// it, and the conversation it was asked beside is left as it was.
    func dismissSideQuestion() async {
        guard let conversation = sideConversation else { return }
        sideConversation = nil
        guard let client else { return }
        do {
            try await client.dropSideQuestion(
                botId: conversation.botId,
                threadId: conversation.threadId,
                sideId: conversation.sideId
            )
            fleetActionErrorMessage = nil
        } catch {
            fleetActionErrorMessage = "Could not end that side question.\u{00A0} \(error.localizedDescription)"
        }
    }

    /// The primary conversation for the selected room or active bot.
    public var activeMainThreadId: String? {
        if case .room = selection { return activeRoom?.threadId }
        return activeBot?.threadId
    }

    /// Leaves any other bot conversation the window was reading.
    public func selectMainThread() {
        selectedThreadId = activeBot?.threadId
        syncViewedThreadPin()
    }

    // MARK: - Other Conversations (BF-2727)

    /// True while the window shows one of the active bot's other
    /// conversations.  Reading is passive: the bot keeps working in its
    /// active conversation, and nothing is sent from the window until that
    /// conversation is made active.
    public var isViewingOtherThread: Bool {
        MacThreadList.isOtherThread(selectedThreadId, of: activeBot)
    }

    /// The conversation being read, when the window shows one of the active
    /// bot's others.
    public var viewedThread: BotTask? {
        guard let picked = selectedThreadId, let bot = activeBot else { return nil }
        return (bot.tasks ?? []).first { $0.threadId == picked && picked != bot.threadId }
    }

    /// Shows one of the active bot's other conversations, reading its first
    /// page when the window does not hold it yet.  A conversation of another
    /// bot, and the active bot's own active conversation, are not opened
    /// here: the first is not this bot's to show, and the second is the Main
    /// Thread row.
    public func viewThread(_ task: BotTask) {
        guard let bot = activeBot, MacThreadList.isOtherThread(task.threadId, of: bot) else { return }
        selectedThreadId = task.threadId
        syncViewedThreadPin()
    }

    /// Returns from another conversation to the active bot's active one.
    public func showActiveThread() {
        selectMainThread()
    }

    // MARK: - Thread Archive (BF-2769)
    //
    // Both routes keep a conversation open while it is being read.  Only the
    // standalone This Mac route can use the native SQLite operation.

    public var canArchiveThreads: Bool {
        guard let tasks = activeBot?.tasks, !tasks.isEmpty else { return false }
        return nativeThreadArchiveChat != nil || (harnessClient != nil && tasks.contains { $0.supportsThreadArchive == true })
    }

    private var nativeThreadArchiveChat: NativeDesktopChat? {
        guard shownHost == .thisMac, status.isConnected, isNativeConnection else { return nil }
        return nativeChat
    }

    func canArchiveThread(bot: Bot, threadId: String) -> Bool {
        guard let task = bot.tasks?.first(where: { $0.threadId.utf8.elementsEqual(threadId.utf8) }) else { return false }
        return nativeThreadArchiveChat != nil || (harnessClient != nil && task.supportsThreadArchive == true)
    }

    var archiveRoute: UUID { connectionGeneration }

    /// The bot's other conversations the window lists under Conversations:
    /// the live ones.  The conversation on screen stays where it
    /// is while it is archived, so putting it away never moves it out
    /// from under the person reading it.
    public var activeThreads: [BotTask] {
        guard let bot = activeBot else { return [] }
        return MacThreadArchive.activeThreads(of: bot, keepInPlace: viewedOtherThreadId)
    }

    /// The bot's other conversations the window lists under Archived.
    public var archivedThreads: [BotTask] {
        guard let bot = activeBot else { return [] }
        return MacThreadArchive.archivedThreads(of: bot, keepInPlace: viewedOtherThreadId)
    }

    /// The bot's own conversation when it has been put away and the
    /// window lists it under Archived: it stays under Conversations while it
    /// is the conversation on screen.
    public var archivedMainThread: BotTask? {
        guard let bot = activeBot else { return nil }
        return MacThreadArchive.archivedMainThread(of: bot, onScreen: !isViewingOtherThread)
    }

    /// Whether the bot's own conversation has been put away, wherever the
    /// window lists it.  The row's own action is Restore
    /// when it has.
    public var isMainThreadArchived: Bool {
        guard let bot = activeBot else { return false }
        return MacThreadArchive.archivedMainThreadTask(of: bot) != nil
    }

    /// The conversation the window is reading among the bot's others.
    private var viewedOtherThreadId: String? {
        isViewingOtherThread ? selectedThreadId : nil
    }

    /// Makes the conversation on screen the bot's active one.  Only a
    /// harness can move it, and only while the bot is idle; on the native
    /// engine the window can read other conversations but not move the
    /// active one.  A refusal is reported in `fleetActionErrorMessage`.
    @discardableResult
    func switchToViewedThread(_ target: ComposerTarget) async -> Bool {
        guard composerTarget == target, viewedThread != nil,
              let client, activeBot?.busy != true else { return false }
        return await switchThread(target, client: client)
    }

    private func switchThread(_ target: ComposerTarget, client: CompanionClient) async -> Bool {
        guard connectionGeneration == target.generation, !Task.isCancelled,
              case .bot(let botId) = target.destination else { return false }
        do {
            let updated = try await client.switchTask(botId: botId, threadId: target.threadId)
            guard connectionGeneration == target.generation, !Task.isCancelled,
                  updated.id == botId, updated.threadId == target.threadId else { return false }
            state.apply(.bot(updated))
            syncViewedThreadPin()
            if composerTarget == target { fleetActionErrorMessage = nil }
            return true
        } catch {
            guard composerTarget == target, !Task.isCancelled else { return false }
            fleetActionErrorMessage = error.localizedDescription
            return false
        }
    }

    /// Whether the conversation on screen can be made the bot's active one
    /// from here: a harness can move it while the bot is idle, and the
    /// native engine cannot.
    public var canSwitchViewedThread: Bool {
        nativeChat == nil && client != nil && activeBot?.busy != true && isViewingOtherThread
    }

    /// Keeps the store's page pin for a conversation being read in step with
    /// the window's pick, so a roster refresh keeps the page on screen and
    /// drops the one that is not.  A pin whose page the window does not hold,
    /// because it was never read or its read failed, starts that page's read,
    /// so choosing the same conversation again retries.
    private var syncingViewedThreadPin = false
    private func syncViewedThreadPin() {
        guard !syncingViewedThreadPin else { return }
        syncingViewedThreadPin = true
        defer { syncingViewedThreadPin = false }
        guard let viewedId = isViewingOtherThread ? selectedThreadId : nil else {
            if let stale = state.viewedBotId, state.viewedThreadId != nil {
                state.viewThread(botId: stale, threadId: nil)
            }
            return
        }
        guard let bot = activeBot else { return }
        let pinnedHere = state.viewedBotId == bot.id && state.viewedThreadId == viewedId
        let held = state.loadedThread[viewedId] == true
        let inFlight = state.loadingThread[viewedId] == true
        if !MacThreadList.pageNeedsReading(pinnedHere: pinnedHere, loaded: held, inFlight: inFlight) { return }
        // A pin left under another bot is dropped by its own owner: the
        // store clears a pin only for the bot that holds it.
        if let stale = state.viewedBotId, stale != bot.id, state.viewedThreadId != nil {
            state.viewThread(botId: stale, threadId: nil)
        }
        guard nativeChat != nil || client != nil else { return }
        if state.viewThread(botId: bot.id, threadId: viewedId) {
            let generation = connectionGeneration
            // Reopening a thread can replace a read started before its pin
            // was cleared.  A replaced first page must not overwrite scrollback.
            viewedThreadLoads[viewedId]?.cancel()
            viewedThreadLoads[viewedId] = Task { [weak self] in
                await self?.loadViewedThread(viewedId, generation: generation)
            }
        }
    }

    /// A conversation on screen that the roster no longer lists takes the
    /// window back to the bot's active one, so the composer never stands
    /// over a conversation that is gone and nothing is sent to it.  A thread
    /// the menubar pinned for this bot is not the roster's to drop.
    private func reconcileViewedThreadPick() {
        guard case .bot(let botId) = selection, let picked = selectedThreadId else { return }
        guard let bot = state.bots.first(where: { $0.id == botId }),
              !MacThreadList.lists(picked, of: bot),
              waitingThreadPin.threadId != picked else { return }
        selectedThreadId = nil
        syncViewedThreadPin()
    }

    /// The conversation Stop interrupts: the one on screen while a turn
    /// runs there (a send into a conversation the harness found idle starts
    /// its turn in that conversation), and otherwise the bot's active
    /// conversation while another one is being read.
    private var interruptTargetThreadId: String? {
        if nativeChat != nil { return activeNativeTurnThreadId }
        return MacThreadList.stopTarget(
            onScreen: activeThreadId,
            screenIsStreaming: hasActiveTurnOnScreen,
            otherThreadShown: isViewingOtherThread,
            activeThread: activeBot?.threadId
        )
    }

    /// True when the conversation on screen has no page and no read in
    /// flight: its first page failed.  Choosing the conversation again
    /// retries the read.
    public var viewedThreadPageIsMissing: Bool {
        guard let viewedId = viewedThread?.threadId else { return false }
        return state.loadedThread[viewedId] != true
            && state.loadingThread[viewedId] != true
            && (state.messages[viewedId] ?? []).isEmpty
    }

    /// Native sends use the conversation on screen directly.
    public var isViewingNativeThread: Bool {
        nativeChat != nil && isViewingOtherThread
    }

    /// Where a harness composer send goes while another conversation is on screen.
    public var viewedThreadSendRoute: MacThreadList.SendRoute? {
        guard isViewingOtherThread, client != nil else { return nil }
        return MacThreadList.sendRoute(hasHarness: true, busy: activeBot?.busy == true)
    }

    /// Sends into the conversation on screen through the per-context route.
    /// While the bot works the harness queues the message there, and the
    /// window holds it as a queued line until it runs; an idle bot starts
    /// the turn in that conversation.  A refusal is reported in
    /// `fleetActionErrorMessage`.
    private func sendToViewedThread(
        _ submission: MacComposerSubmission,
        client: CompanionClient
    ) async -> Bool {
        let target = submission.target
        guard composerTarget == target, !Task.isCancelled,
              case .bot(let botId) = target.destination else { return false }
        do {
            let prompt = try await uploadAttachments(submission, client: client)
            guard isCurrentSend(submission) else { return false }
            let result = try await client.send(
                text: prompt,
                toBot: botId,
                otherThread: target.threadId,
                idempotencyKey: UUID().uuidString
            )
            composerDrafts.didSend(submission)
            guard connectionGeneration == target.generation else { return true }
            //  The row keeps the text the person typed and the files that went
            //  with it,  so an Edit puts both back the way the ordinary send
            //  does;  without the files an Edit would send the words alone.
            rememberQueuedSend(result, threadId: target.threadId, text: submission.text, attachments: submission.attachments)
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard composerTarget == target, !Task.isCancelled else { return false }
            fleetActionErrorMessage = error.localizedDescription
            return false
        }
    }

    @Published private var queuedRowActions: Set<MacQueuedSendTarget> = []
    @Published private var queuedThreadStops: Set<ComposerTarget> = []

    func queuedSends(for target: ComposerTarget) -> [QueuedSend] {
        guard composerTarget == target else { return [] }
        return (state.pendingQueued[target.threadId] ?? []).filter(\.queued)
    }

    public var canActOnQueuedSends: Bool { harnessClient != nil }

    func queuedSendTarget(for entry: QueuedSend, conversation: ComposerTarget) -> MacQueuedSendTarget? {
        guard canActOnQueuedSends, let target = MacQueuedSendTarget(conversation: conversation, entry: entry),
              !queuedRowActions.contains(target), !queuedThreadStops.contains(conversation),
              target.entry(whileShowing: composerTarget, in: queuedSends(for: conversation)) != nil else { return nil }
        return target
    }

    func performQueuedSendAction(_ action: MacQueuedSendAction, target: MacQueuedSendTarget) async {
        let conversation = target.conversation
        guard !Task.isCancelled, let client = harnessClient, !queuedThreadStops.contains(conversation),
              let entry = target.entry(whileShowing: composerTarget, in: queuedSends(for: conversation)),
              queuedRowActions.insert(target).inserted else { return }
        defer { queuedRowActions.remove(target) }
        do {
            try await client.cancelQueued(botId: target.botID, queueId: target.queueID)
            if connectionGeneration == conversation.generation {
                state.cancelPendingQueued(threadId: conversation.threadId, queueId: target.queueID)
            }
            if action == .edit {
                composerDrafts.didTakeBack(conversation, text: entry.rawText ?? entry.text, attachments: entry.attachments)
                if composerTarget == conversation { focusComposer() }
            }
        } catch {
            guard composerTarget == conversation, !Task.isCancelled else { return }
            fleetActionErrorMessage = error.localizedDescription
        }
    }

    func queuedThreadStopTarget(for conversation: ComposerTarget) -> MacQueuedThreadStopTarget? {
        guard canActOnQueuedSends, !queuedThreadStops.contains(conversation),
              !queuedRowActions.contains(where: { $0.conversation == conversation }) else { return nil }
        return MacQueuedThreadStopTarget(
            conversation: conversation, entries: queuedSends(for: conversation),
            runningThreadID: queuedRunningThread(for: conversation)
        )
    }

    func stopTurnForQueuedMessages(_ target: MacQueuedThreadStopTarget) async {
        let conversation = target.conversation
        guard !Task.isCancelled, let client = harnessClient,
              target.isCurrent(whileShowing: composerTarget, entries: queuedSends(for: conversation),
                               runningThreadID: queuedRunningThread(for: conversation)),
              !queuedRowActions.contains(where: { $0.conversation == conversation }),
              queuedThreadStops.insert(conversation).inserted else { return }
        defer { queuedThreadStops.remove(conversation) }
        do {
            try await client.stopTurnForQueuedMessages(target)
        } catch {
            guard composerTarget == conversation, !Task.isCancelled else { return }
            fleetActionErrorMessage = error.localizedDescription
        }
    }

    private func queuedRunningThread(for conversation: ComposerTarget) -> String? {
        guard composerTarget == conversation else { return nil }
        switch conversation.destination {
        case .bot(let botID):
            guard let bot = activeBot, bot.id.utf8.elementsEqual(botID.utf8), bot.busy == true,
                  !state.rooms.contains(where: { $0.busyBotId?.utf8.elementsEqual(botID.utf8) == true }) else { return nil }
            return bot.inflightThreadId ?? bot.threadId
        case .room:
            // Room sends do not return a host queue snapshot for a guarded
            // stop. The regular conversation Stop remains available.
            return nil
        }
    }

    /// Reads a conversation's first page from whichever host the window is
    /// on: the native store on This Mac without a harness, and the harness
    /// API everywhere else.  A failed read keeps the pick and says so
    /// through the store, the way a failed page does on the phone.
    private func loadViewedThread(_ threadId: String, generation: UUID) async {
        guard connectionGeneration == generation, !Task.isCancelled else { return }
        defer {
            if connectionGeneration == generation, !Task.isCancelled {
                viewedThreadLoads.removeValue(forKey: threadId)
            }
        }
        do {
            let page: (messages: [Message], hasMore: Bool?)
            if let nativeChat {
                let transcript = try await nativeChat.recentTranscript(threadId: threadId)
                page = (transcript.messages, transcript.hasMore)
            } else if let client {
                let transcript = try await client.messages(threadId: threadId, limit: 200)
                page = (transcript.messages, transcript.hasMore)
            } else {
                state.threadTranscriptFailed(threadId: threadId)
                return
            }
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            state.threadTranscriptLoaded(threadId: threadId, messages: page.messages, hasMore: page.hasMore)
        } catch {
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            state.threadTranscriptFailed(threadId: threadId)
        }
    }

    var canManageBots: Bool {
        status.isConnected && (nativeChat != nil || client != nil) && !isDeletingBot
    }

    func presentNewBot() {
        guard canManageBots, !isCreatingBot else { return }
        botEditor = MacBotEditorTarget(generation: connectionGeneration, isNative: nativeChat != nil, bot: nil)
    }

    func presentBotSettings(_ bot: Bot) {
        guard canManageBots, let current = state.bots.first(where: { $0.id == bot.id }) else { return }
        botEditor = MacBotEditorTarget(generation: connectionGeneration, isNative: nativeChat != nil, bot: current)
    }

    func canEditNativeModel(_ target: MacBotEditorTarget) async -> Bool {
        guard target.isNative, connectionGeneration == target.generation,
              let nativeChat, let bot = target.bot,
              MacModelSettings.canEditNativeModel(instanceID: bot.modelSelection.instanceId) else { return false }
        let editable = await nativeChat.canEditModel(botId: bot.id, instanceID: bot.modelSelection.instanceId)
        return editable && connectionGeneration == target.generation && status.isConnected
    }

    private func currentMemoryTarget(_ target: MacBotEditorTarget) throws -> (DatabaseService, Bot) {
        guard target.isNative, botEditor?.id == target.id, connectionGeneration == target.generation,
              nativeChat != nil, canManageBots, let store = nativeStore, let bot = target.bot,
              state.bots.contains(where: {
                  $0.id.utf8.elementsEqual(bot.id.utf8) && $0.threadId.utf8.elementsEqual(bot.threadId.utf8)
                      && $0.createdAt == bot.createdAt && $0.hidden != true && $0.off != true
              }) else { throw NativeBotMemoryError.changed }
        return (store, bot)
    }

    func readBotMemory(_ target: MacBotEditorTarget) async throws -> NativeBotMemorySnapshot {
        let (store, bot) = try currentMemoryTarget(target)
        let result = try await store.readBotMemory(for: bot)
        guard try currentMemoryTarget(target).0 === store else { throw NativeBotMemoryError.changed }
        return result
    }

    /// A successful write remains committed if the window switches hosts.
    /// Drop the result for a retired editor without reporting a failed save.
    func saveBotMemory(
        _ target: MacBotEditorTarget, original: NativeBotMemorySnapshot, text: String
    ) async throws -> NativeBotMemorySnapshot? {
        let (store, bot) = try currentMemoryTarget(target)
        let result = try await store.saveBotMemory(for: bot, original: original, text: text)
        guard let current = try? currentMemoryTarget(target), current.0 === store else { return nil }
        return result
    }

    func readBotMemoryTopic(_ target: MacBotEditorTarget, snapshot: NativeBotMemorySnapshot, topic: NativeBotMemoryTopic) async throws -> String {
        let (store, bot) = try currentMemoryTarget(target)
        let result = try await store.readBotMemoryTopic(for: bot, snapshot: snapshot, topic: topic)
        guard try currentMemoryTarget(target).0 === store else { throw NativeBotMemoryError.changed }
        return result
    }

    func confirmDeleteBot(_ bot: Bot) {
        guard canManageBots, let current = state.bots.first(where: { $0.id == bot.id }) else { return }
        botToDelete = MacBotDeletionTarget(generation: connectionGeneration, bot: current)
    }

    func createBot(name: String, target: MacBotEditorTarget) async throws {
        try requireBotConnection(target.generation)
        guard !isCreatingBot else { throw MacBotActionError.creationInProgress }
        isCreatingBot = true
        defer {
            if connectionGeneration == target.generation { isCreatingBot = false }
        }

        let bot: Bot
        if let nativeChat {
            bot = try await nativeChat.createBot(name: name)
        } else if let client {
            bot = try await client.createBot(name: name)
        } else {
            throw MacBotActionError.connectionChanged
        }
        try requireBotConnection(target.generation)
        state.apply(.bot(bot))
        selection = .bot(bot.id)
        selectedThreadId = bot.threadId
        syncViewedThreadPin()
        fleetActionErrorMessage = nil
    }

    func saveBotSettings(
        _ patch: BotProfilePatch,
        target: MacBotEditorTarget,
        backupEdit: NativeCodexBackupEdit? = nil
    ) async throws {
        try requireBotConnection(target.generation)
        guard target.isNative == (nativeChat != nil),
              target.isNative || backupEdit == nil else { throw MacBotActionError.connectionChanged }
        guard let bot = target.bot, let current = state.bots.first(where: {
            $0.id.utf8.elementsEqual(bot.id.utf8) && $0.threadId.utf8.elementsEqual(bot.threadId.utf8)
        }) else {
            throw MacBotActionError.botUnavailable
        }

        let updated: Bot
        if let nativeChat {
            if patch.modelSelection != nil, current.modelSelection != bot.modelSelection {
                throw MacBotActionError.modelSettingsChanged
            }
            updated = try await nativeChat.updateProfile(botId: bot.id, patch: patch, backupEdit: backupEdit)
        } else if let client {
            updated = try await client.updateProfile(botId: bot.id, patch: patch)
        } else {
            throw MacBotActionError.connectionChanged
        }
        try requireBotConnection(target.generation)
        if nativeChat != nil {
            let index = try nativeProfileIndex(for: updated, savedFor: bot)
            if patch.modelSelection != nil { state.bots[index].modelSelection = updated.modelSelection }
        } else {
            guard state.bots.contains(where: { $0.id.utf8.elementsEqual(bot.id.utf8) }),
                  updated.id.utf8.elementsEqual(bot.id.utf8) else { throw MacBotActionError.botUnavailable }
            state.apply(.bot(updated))
        }
        fleetActionErrorMessage = nil
    }

    private func resetAvatarCache() {
        avatarCacheGeneration = UUID()
        avatarCache.removeAllObjects()
        for pending in avatarFetches.values {
            pending.task.cancel()
        }
        avatarFetches.removeAll()
    }

    var canUploadAvatar: Bool {
        harnessClient != nil && nativeChat == nil
    }

    func avatarData(forPath path: String?) async -> Data? {
        guard let path, let client = harnessClient else { return nil }
        let key = path as NSString
        if let cached = avatarCache.object(forKey: key) { return cached as Data }
        let generation = avatarCacheGeneration
        let fetch: (id: UUID, task: Task<Data?, Never>)
        if let pending = avatarFetches[path] {
            fetch = pending
        } else {
            let pending = (
                id: UUID(),
                task: Task<Data?, Never> { try? await client.avatar(path: path) }
            )
            avatarFetches[path] = pending
            fetch = pending
        }
        let data = await fetch.task.value
        if avatarFetches[path]?.id == fetch.id { avatarFetches.removeValue(forKey: path) }
        guard !Task.isCancelled, generation == avatarCacheGeneration, let data else { return nil }
        avatarCache.setObject(data as NSData, forKey: key, cost: data.count)
        return data
    }

    func uploadAvatarPack(
        _ data: Data,
        mime: String,
        crop: AvatarCrop,
        recolorable: AvatarRecolorable,
        target: MacBotEditorTarget
    ) async throws -> Bot {
        try requireBotConnection(target.generation)
        guard !target.isNative, let client = harnessClient else { throw MacBotActionError.connectionChanged }
        guard let bot = target.bot, state.bots.contains(where: {
            $0.id.utf8.elementsEqual(bot.id.utf8) && $0.threadId.utf8.elementsEqual(bot.threadId.utf8)
        }) else {
            throw MacBotActionError.botUnavailable
        }
        let avatarUrl = try await client.uploadAvatar(data: data, mime: mime)
        try requireBotConnection(target.generation)
        let patch = BotProfilePatch(
            avatarUrl: .set(avatarUrl),
            avatarCrop: crop,
            recolorable: recolorable
        )
        let updated = try await client.updateProfile(botId: bot.id, patch: patch)
        try requireBotConnection(target.generation)
        guard state.bots.contains(where: { $0.id.utf8.elementsEqual(bot.id.utf8) }),
              updated.id.utf8.elementsEqual(bot.id.utf8) else { throw MacBotActionError.botUnavailable }
        avatarCache.removeObject(forKey: avatarUrl as NSString)
        state.apply(.bot(updated))
        fleetActionErrorMessage = nil
        return updated
    }

    private func nativeProfileIndex(for saved: Bot, savedFor target: Bot) throws -> Int {
        guard saved.id.utf8.elementsEqual(target.id.utf8), saved.threadId.utf8.elementsEqual(target.threadId.utf8),
              let index = state.bots.firstIndex(where: {
                  $0.id.utf8.elementsEqual(saved.id.utf8) && $0.threadId.utf8.elementsEqual(saved.threadId.utf8)
              }) else { throw MacBotActionError.botUnavailable }
        return index
    }

    private func skillAccess(for target: MacBotEditorTarget) -> Result<(CompanionClient, String), MacBotActionError> {
        guard connectionGeneration == target.generation, status.isConnected else {
            return .failure(.connectionChanged)
        }
        guard let botId = target.bot?.id, state.bot(botId) != nil else {
            return .failure(.botUnavailable)
        }
        guard let harnessClient else { return .failure(.skillsUnavailable) }
        return .success((harnessClient, botId))
    }

    func botSkillsUnavailableReason(for target: MacBotEditorTarget) -> String? {
        if case .failure(let error) = skillAccess(for: target) { return error.localizedDescription }
        return nil
    }

    func canImportSkillFolder(for target: MacBotEditorTarget) -> Bool {
        guard shownHost == .thisMac, connectedNotificationSource == .localHarness,
              case let .success((client, botID)) = skillAccess(for: target),
              let original = target.bot else { return false }
        let matches = state.bots.filter { $0.id.utf8.elementsEqual(botID.utf8) }
        return matches.count == 1 && matches[0].createdAt == original.createdAt
            && client.canImportLocalSkillFolder
    }

    func importSkillFolder(_ folder: URL, for target: MacBotEditorTarget) async throws -> SkillListing {
        guard canImportSkillFolder(for: target) else { throw MacBotActionError.connectionChanged }
        let imported = try await withBotSkills(for: target) { client, botId in
            try await client.importLocalSkillFolder(botId: botId, folder: folder)
        }
        guard canImportSkillFolder(for: target) else { throw MacBotActionError.connectionChanged }
        return imported
    }

    func withBotSkills<Value>(
        for target: MacBotEditorTarget,
        _ operation: (CompanionClient, String) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let (client, botId) = try skillAccess(for: target).get()
        let value = try await operation(client, botId)
        try Task.checkCancellation()
        _ = try skillAccess(for: target).get()
        return value
    }

    /// Change the model for the conversation on screen, from its header.
    /// When the thread carries its own selection, the choice rewrites that
    /// override through the task route; otherwise it writes the bot's saved
    /// selection through the same profile patch the bot editor sends.  The
    /// choice is validated by the editor's own rule first, so a change here
    /// and a change in the editor are one mechanism with one effect.
    func changeModelSelection(_ selection: ModelSelection, for bot: Bot, inThread threadId: String) async {
        guard canManageBots else { return }
        let task = bot.tasks?.first { $0.threadId == threadId }
        let stored = task?.modelSelection ?? bot.modelSelection
        if let problem = MacModelSettings.problem(
            selection: selection,
            roster: modelInstances,
            storedFallbacks: stored.fallbacks?.count ?? 0
        ) {
            fleetActionErrorMessage = problem
            return
        }
        let generation = connectionGeneration
        do {
            try requireBotConnection(generation)
            if let task, task.modelSelection != nil {
                guard task.modelSelection != selection else { return }
                guard let client = harnessClient else { throw MacBotActionError.connectionChanged }
                let updated = try await client.updateTaskModelSelection(botId: bot.id, threadId: threadId, selection: selection)
                try requireBotConnection(generation)
                applyTaskSelection(updated, of: bot.id)
            } else {
                guard bot.modelSelection != selection else { return }
                let patch = BotProfilePatch(modelSelection: selection)
                let updated: Bot
                if let nativeChat {
                    updated = try await nativeChat.updateProfile(botId: bot.id, patch: patch)
                } else if let client {
                    updated = try await client.updateProfile(botId: bot.id, patch: patch)
                } else {
                    throw MacBotActionError.connectionChanged
                }
                try requireBotConnection(generation)
                if nativeChat != nil {
                    let index = try nativeProfileIndex(for: updated, savedFor: bot)
                    state.bots[index].modelSelection = updated.modelSelection
                } else {
                    state.apply(.bot(updated))
                }
            }
            fleetActionErrorMessage = nil
            fleetActionNotice = "\(bot.name) now runs on \(selection.model)."
        } catch {
            guard connectionGeneration == generation else { return }
            fleetActionErrorMessage = "Could not change \(bot.name)'s model.\u{00A0} \(error.localizedDescription)"
        }
    }

    /// The harness's answer for one thread's model selection, folded into
    /// the roster at once, the way the archive stamp is.
    private func applyTaskSelection(_ task: BotTask, of botId: String) {
        guard let index = state.bots.firstIndex(where: { $0.id == botId }),
              var tasks = state.bots[index].tasks,
              let taskIndex = tasks.firstIndex(where: { $0.threadId == task.threadId }) else { return }
        tasks[taskIndex].modelSelection = task.modelSelection
        tasks[taskIndex].activeModelSelection = task.activeModelSelection
        state.bots[index].tasks = tasks
    }

    func deleteBot(_ target: MacBotDeletionTarget) async {
        guard !isDeletingBot else { return }
        let id = target.bot.id
        do {
            try requireBotConnection(target.generation)
            guard state.bots.contains(where: { $0.id == id }) else { return }
            isDeletingBot = true
            defer {
                if connectionGeneration == target.generation { isDeletingBot = false }
            }

            if let nativeChat {
                try await nativeChat.deleteBot(id: id)
            } else if let client {
                try await client.deleteBot(id: id)
            } else {
                throw MacBotActionError.connectionChanged
            }
            try requireBotConnection(target.generation)
            state.apply(.botDeleted(botId: id))
            if selection == .bot(id) {
                let nextBot = BotOrganize.visibleSelection(nil, among: state.bots)
                selection = nextBot.map { SidebarSelection.bot($0.id) }
                selectedThreadId = nextBot?.threadId
                syncViewedThreadPin()
            }
            fleetActionErrorMessage = nil
            fleetActionNotice = "Deleted \(target.bot.name)."
            syncSystemSurfaces(force: true)
        } catch {
            guard connectionGeneration == target.generation else { return }
            fleetActionErrorMessage = "Could not delete \(target.bot.name).\u{00A0} \(error.localizedDescription)"
        }
    }

    /// Sidebar order for the host shown in the window.
    @Published public private(set) var sidebarSectionOrder: [String] = []

    /// The current host's sort mode and manual bot order.
    @Published public private(set) var botListSortMode: BotListSortMode = .recent
    @Published public private(set) var botListOrder: [String] = []

    /// Capture synchronously, before a menu or drag handler schedules its task.
    func withCurrentSidebar(_ action: @escaping @MainActor (MacSession) async -> Void) {
        let generation = connectionGeneration
        guard status.isConnected else { return }
        Task { [weak self] in
            guard let self, self.connectionGeneration == generation, !Task.isCancelled else { return }
            await action(self)
        }
    }

    private func applySidebarPreferences(_ preferences: MacSidebarPreferences) {
        sidebarSectionOrder = preferences.sectionOrder
        botListSortMode = preferences.sortMode
        botListOrder = preferences.botOrder
    }

    private func updateNativeSidebarPreferences(_ update: (inout MacSidebarPreferences) -> Void) -> Bool {
        guard shownHost == .thisMac, isNativeConnection, nativeStore != nil else { return false }
        var preferences = nativeSidebarPreferences.load()
        update(&preferences)
        nativeSidebarPreferences.save(preferences)
        applySidebarPreferences(preferences)
        fleetActionErrorMessage = nil
        return true
    }

    /// The groups the sidebar shows.  The rules live in CompanionCore beside
    /// the phone's own, so both surfaces agree on what a section is and on
    /// where it sits.
    var sidebarGroups: [MacSidebarGroup] {
        var activityByThread: [String: Double] = [:]
        for bot in state.bots {
            let loaded = ([bot.threadId] + (bot.tasks ?? []).map { $0.threadId })
                .compactMap { state.messages[$0]?.last?.at }
                .max()
            let activity = ChatListOrder.activity(
                createdAt: bot.createdAt,
                taskActivities: (bot.tasks ?? []).map { $0.lastActivity ?? $0.createdAt },
                loadedMessageAt: loaded
            )
            activityByThread[bot.threadId] = activity
            for task in bot.tasks ?? [] { activityByThread[task.threadId] = activity }
        }
        return MacSidebarOrganization.groups(
            bots: state.bots,
            rooms: state.rooms,
            order: sidebarSectionOrder,
            manualBotOrder: botListSortMode == .manual ? botListOrder : nil,
            activity: { threadId in activityByThread[threadId] ?? 0 }
        )
    }

    /// The sections the roster has, in the order they are shown.
    var sidebarSectionNames: [String] {
        BotOrganize.sectionNames(bots: state.bots, rooms: state.rooms, order: sidebarSectionOrder)
    }

    /// Read the saved order of the sections.  A window that cannot read it
    /// falls back to the names, which is what it showed before.
    func refreshSidebarSectionOrder() async {
        guard let client else { return }
        let generation = connectionGeneration
        do {
            let config = try await client.config()
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            applySidebarPreferences(MacSidebarPreferences(
                sectionOrder: config.sidebarSectionOrder ?? [],
                sortMode: BotListSortMode(configValue: config.botListSortMode),
                botOrder: config.botListOrder ?? []
            ))
            busySendDefault = config.busySendDefault
            busySendConfigLoaded = true
        } catch {
            // The order is a convenience, and the names are a fine order.
        }
    }

    /// Pin, unpin, archive, restore, mark unread, chief of staff and move to
    /// a section.  The desktop app and the phone both offer these on the
    /// roster, and the Mac window offers them now.
    func organizeBot(_ bot: Bot, _ patch: BotOrganizePatch, on generation: UUID, notice: String) async {
        do {
            try requireBotConnection(generation)
            guard state.bots.contains(where: {
                $0.id.utf8.elementsEqual(bot.id.utf8) && $0.threadId.utf8.elementsEqual(bot.threadId.utf8)
            }) else { throw MacBotActionError.botUnavailable }
            if let nativeChat, isNativeConnection {
                // The ordered profile stream applies this write to every window.
                try await nativeChat.organizeBot(bot, patch: patch)
            } else if let client = harnessClient {
                let updated = try await client.organizeBot(id: bot.id, patch: patch)
                try requireBotConnection(generation)
                guard updated.id.utf8.elementsEqual(bot.id.utf8),
                      updated.threadId.utf8.elementsEqual(bot.threadId.utf8),
                      state.bot(bot.id)?.threadId.utf8.elementsEqual(bot.threadId.utf8) == true
                else { throw MacBotActionError.botUnavailable }
                for folded in BotOrganize.botsToApply(after: updated, in: state.bots) {
                    state.apply(.bot(folded))
                }
                reconcileVisibleBot()
            } else {
                throw MacBotActionError.connectionChanged
            }
            try requireBotConnection(generation)
            fleetActionErrorMessage = nil
            fleetActionNotice = notice
        } catch {
            guard connectionGeneration == generation else { return }
            fleetActionErrorMessage = "Could not update \(bot.name).\u{00A0} \(error.localizedDescription)"
        }
    }

    /// Fold the reply into the roster without activating the conversation.
    func archiveThread(bot: Bot, threadId: String, archived: Bool, notice: String, on generation: UUID) async {
        guard generation == connectionGeneration, canArchiveThread(bot: bot, threadId: threadId),
              let original = bot.tasks?.first(where: { $0.threadId.utf8.elementsEqual(threadId.utf8) }),
              let current = state.bot(bot.id), current.id.utf8.elementsEqual(bot.id.utf8),
              canArchiveThread(bot: current, threadId: threadId),
              let live = current.tasks?.first(where: { $0.threadId.utf8.elementsEqual(threadId.utf8) }),
              live.archivedAt == original.archivedAt else { return }
        do {
            try requireBotConnection(generation)
            let updated: BotTask
            if let native = nativeThreadArchiveChat {
                updated = try await native.setThreadArchived(
                    botId: bot.id, threadId: threadId, expectedArchivedAt: original.archivedAt, archived: archived
                )
            } else if let client = harnessClient {
                updated = try await client.archiveTask(botId: bot.id, threadId: threadId, archived: archived)
            } else {
                throw MacBotActionError.connectionChanged
            }
            try requireBotConnection(generation)
            guard updated.threadId.utf8.elementsEqual(threadId.utf8), (updated.archivedAt != nil) == archived else { return }
            let applied = state.applyArchiveReply(updated, botID: bot.id, original: original, archived: archived)
            guard applied || state.bot(bot.id)?.tasks?.contains(where: {
                $0.threadId == threadId && $0.archivedAt == updated.archivedAt
            }) == true else { return }
            fleetActionErrorMessage = nil
            fleetActionNotice = notice
            // An archived main conversation can arrive with no pin capability.
            // Refresh the capability alone so this read cannot overwrite a pin event.
            if !archived, threadId.utf8.elementsEqual(bot.threadId.utf8),
               state.bot(bot.id)?.supportsScopedMessagePins != true, let native = nativeThreadArchiveChat,
               (try? await native.supportsBotMessagePins(botId: bot.id, threadId: threadId)) == true,
               connectionGeneration == generation, !Task.isCancelled,
               let index = state.bots.firstIndex(where: {
                   $0.id.utf8.elementsEqual(bot.id.utf8) && $0.threadId.utf8.elementsEqual(threadId.utf8)
                       && !MacThreadArchive.isArchived(threadId: threadId, of: $0)
               }) {
                state.bots[index].supportsScopedMessagePins = true
            }
        } catch {
            guard connectionGeneration == generation else { return }
            fleetActionErrorMessage = error.localizedDescription
        }
    }

    var hasNativeRooms: Bool { isNativeConnection && nativeChat != nil && status.isConnected }

    /// The local fleet source removes the scoped pin flag from imported (read-only)
    /// Rooms.  The database separately checks native ownership on every edit.
    func canOrganizeRoom(_ room: Room) -> Bool {
        guard status.isConnected else { return false }
        if isNativeConnection { return nativeChat != nil && room.supportsScopedMessagePins == true }
        return client != nil
    }

    var roomMemberCandidates: [Bot] {
        guard hasNativeRooms else { return [] }
        return state.bots.filter {
            $0.hidden != true && !$0.isOff && !MacThreadArchive.isArchived(threadId: $0.threadId, of: $0)
        }
    }

    func availableRoomMembers(on generation: UUID) async -> [Bot] {
        guard generation == connectionGeneration, hasNativeRooms, let nativeChat else { return [] }
        let eligible = await nativeChat.availableRoomMembers(roomMemberCandidates)
        return generation == connectionGeneration && hasNativeRooms ? eligible : []
    }

    func canEditRoomMembers(_ room: Room) -> Bool {
        guard hasNativeRooms, room.supportsScopedMessagePins == true,
              let current = state.rooms.first(where: { $0.id.utf8.elementsEqual(room.id.utf8) }),
              current.supportsScopedMessagePins == true, current.hasSameNativeAudience(as: room),
              !current.isWorking, nativeTurns[room.threadId] == nil else { return false }
        return !isSending || activeThreadId != room.threadId
    }

    func changeRoomMembers(
        _ room: Room, members: [Bot], responder: GroupResponder, bulletin: String, on generation: UUID
    ) async throws {
        try requireBotConnection(generation)
        guard canEditRoomMembers(room), let nativeChat else { throw MacBotActionError.roomUnavailable }
        let committed = try await nativeChat.changeRoomMembers(
            room, members: members, responder: responder, bulletin: bulletin
        )
        guard connectionGeneration == generation else { return }
        // The observer can arrive after dismissal or already have applied a later edit.
        if let index = state.rooms.firstIndex(where: { $0.hasSameNativeAudience(as: room) }) {
            var updated = state.rooms[index]
            updated.memberIds = committed.memberIds
            updated.defaultResponder = committed.defaultResponder
            updated.bulletin = committed.bulletin
            state.rooms[index] = updated
        }
        fleetActionErrorMessage = nil
        fleetActionNotice = "Updated Room settings for \(room.name)."
    }

    private struct RoomEditTarget: Hashable {
        let connection: UUID
        let roomID: String
    }
    @Published private var pendingRoomEdits: Set<RoomEditTarget> = []

    func canEditHostedRoom(_ room: Room) -> Bool {
        harnessClient != nil && HostedRoomChange.canEdit(in: room) &&
            !pendingRoomEdits.contains(RoomEditTarget(connection: connectionGeneration, roomID: room.id))
    }

    func canRenameRoom(_ room: Room) -> Bool {
        guard let current = state.rooms.first(where: { $0.id.utf8.elementsEqual(room.id.utf8) }) else { return false }
        if hasNativeRooms {
            // Imported Rooms are read-only even when they have valid route IDs.
            return canOrganizeRoom(room) && canOrganizeRoom(current) &&
                !room.isBotToBot && !current.isBotToBot &&
                ConversationImage.isRouteID(current.id) && ConversationImage.isRouteID(current.threadId) &&
                current.threadId.utf8.elementsEqual(room.threadId.utf8) &&
                current.name.utf8.elementsEqual(room.name.utf8)
        }
        return canEditHostedRoom(current) && HostedRoomChange.rename(room.name).isCurrent(in: current, original: room)
    }

    func hostedRoomLeads(_ room: Room) -> [Bot] {
        HostedRoomChange.availableResponders(in: room, bots: state.bots)
    }

    private func editHostedRoom(_ room: Room, change: HostedRoomChange, on generation: UUID) async throws {
        try requireBotConnection(generation)
        let stale = APIError.transport("This Room changed.\u{00A0} Open its controls again.")
        guard let client = harnessClient, let current = state.rooms.first(where: { $0.id == room.id }),
              canEditHostedRoom(current), change.isCurrent(in: current, original: room) else { throw stale }
        if case .responder = change, activeRoom?.id != room.id { throw stale }
        let target = RoomEditTarget(connection: generation, roomID: room.id)
        pendingRoomEdits.insert(target)
        defer { pendingRoomEdits.remove(target) }
        let token = state.hydrationToken
        _ = try await client.editHostedRoom(current, change: change, bots: state.bots)
        try requireBotConnection(generation)
        guard harnessClient != nil,
              state.confirmRoomEdit(change, original: room, ifUnchangedSince: token) else { throw stale }
    }

    func changeHostedResponder(_ responder: GroupResponder, in room: Room, on generation: UUID) async {
        do {
            try await editHostedRoom(room, change: .responder(responder), on: generation)
            fleetActionErrorMessage = nil
            fleetActionNotice = "Updated the default responder for \(room.name)."
        } catch {
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            fleetActionErrorMessage = "Couldn’t change the responder for \(room.name).\u{00A0} \(error.localizedDescription)"
        }
    }

    /// The window captures the route when the menu opens, before the editing task runs.
    func organizeRoom(
        _ room: Room, change: NativeRoomOrganizationChange, on generation: UUID
    ) async throws {
        try requireBotConnection(generation)
        guard canOrganizeRoom(room), let current = state.rooms.first(where: {
            $0.id.utf8.elementsEqual(room.id.utf8) && $0.threadId.utf8.elementsEqual(room.threadId.utf8)
        }), canOrganizeRoom(current) else { throw MacBotActionError.roomUnavailable }

        let notice: String
        switch change {
        case .rename(let name):
            notice = "Renamed \(room.name) to \(name)."
        case .section(let section):
            notice = section.map { "Moved \(current.name) to \($0)." } ?? "Took \(current.name) out of its section."
        }
        if isNativeConnection, let nativeChat {
            // Apply the commit through the ordered Room settings stream only.
            try await nativeChat.changeRoomOrganization(room, change: change)
        } else if case .rename(let name) = change {
            try await editHostedRoom(room, change: .rename(name), on: generation)
        } else if let client, case .section(let section) = change {
            guard current.section == room.section else { throw MacBotActionError.roomUnavailable }
            let patch = RoomPatch(section: section.map { BotProfilePatch.SectionString.set($0) } ?? .clear)
            let updated = try await client.updateRoom(id: room.id, patch: patch)
            try requireBotConnection(generation)
            guard updated.id.utf8.elementsEqual(room.id.utf8),
                  updated.threadId.utf8.elementsEqual(room.threadId.utf8),
                  let index = state.rooms.firstIndex(where: {
                      $0.id.utf8.elementsEqual(room.id.utf8) && $0.threadId.utf8.elementsEqual(room.threadId.utf8)
                  }) else { throw MacBotActionError.roomUnavailable }
            // A whole response can predate a concurrent pin or working-state event.
            if state.rooms[index].section == room.section { state.rooms[index].section = updated.section }
        } else {
            throw MacBotActionError.connectionChanged
        }
        try requireBotConnection(generation)
        fleetActionErrorMessage = nil
        fleetActionNotice = notice
    }

    func moveRoom(_ room: Room, section: String?, on generation: UUID) async {
        do {
            try await organizeRoom(room, change: .section(section), on: generation)
        } catch {
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            fleetActionErrorMessage = "Could not update \(room.name).\u{00A0} \(error.localizedDescription)"
        }
    }
    /// Save section order on the host shown in the window.
    func saveSidebarSectionOrder(_ order: [String]) async {
        let generation = connectionGeneration
        do {
            try requireBotConnection(generation)
            if updateNativeSidebarPreferences({ $0.sectionOrder = order }) { return }
            guard let client else { throw MacBotActionError.connectionChanged }
            let status = try await client.updateSidebarSectionOrder(order)
            try requireBotConnection(generation)
            sidebarSectionOrder = status.sidebarSectionOrder ?? order
            fleetActionErrorMessage = nil
        } catch {
            guard connectionGeneration == generation else { return }
            fleetActionErrorMessage = "Could not save the section order.\u{00A0} \(error.localizedDescription)"
        }
    }

    /// Move a section up or down the list and save the new order.  The saved
    /// order may be empty:  the names come from the roster.
    func moveSidebarSection(_ name: String, up: Bool) async {
        var order = sidebarSectionNames
        guard let index = order.firstIndex(of: name) else { return }
        let target = up ? index - 1 : index + 1
        guard order.indices.contains(target) else { return }
        order.swapAt(index, target)
        await saveSidebarSectionOrder(order)
    }

    /// Drag the sidebar's sections into a new order and save it.  Only the
    /// named sections move: the plain Bots and Rooms groups keep their
    /// places after them, so a drag that starts or ends there is refused.
    func moveSidebarSections(from source: IndexSet, to destination: Int, displayed: [String]) async {
        guard let names = MacSidebarOrganization.sectionOrderAfterMove(
            displayed: displayed, current: sidebarSectionNames, from: source, to: destination
        ) else { return }
        await saveSidebarSectionOrder(names)
    }

    /// Save the sort mode on the host shown in the window.
    func saveBotListSortMode(_ mode: BotListSortMode) async {
        let generation = connectionGeneration
        do {
            try requireBotConnection(generation)
            if updateNativeSidebarPreferences({ $0.sortMode = mode }) { return }
            guard let client else { throw MacBotActionError.connectionChanged }
            let status = try await client.updateBotListOrder(mode: mode, order: nil)
            try requireBotConnection(generation)
            botListSortMode = BotListSortMode(configValue: status.botListSortMode)
            fleetActionErrorMessage = nil
        } catch {
            guard connectionGeneration == generation else { return }
            fleetActionErrorMessage = "Could not save the bot list order.\u{00A0} \(error.localizedDescription)"
        }
    }

    /// Save the owner's manual bot order.
    func saveBotListOrder(_ order: [String]) async {
        let generation = connectionGeneration
        do {
            try requireBotConnection(generation)
            if updateNativeSidebarPreferences({ $0.botOrder = order }) { return }
            guard let client else { throw MacBotActionError.connectionChanged }
            let status = try await client.updateBotListOrder(mode: nil, order: order)
            try requireBotConnection(generation)
            botListOrder = status.botListOrder ?? order
            fleetActionErrorMessage = nil
        } catch {
            guard connectionGeneration == generation else { return }
            fleetActionErrorMessage = "Could not save the bot order.\u{00A0} \(error.localizedDescription)"
        }
    }

    /// Drag bots inside one sidebar group into a new order (manual mode)
    /// and save the whole manual order.  The saved list is built from the
    /// groups as shown, so what the owner sees is what is saved; the
    /// groups themselves do not move.
    func moveBotsInSidebar(group: MacSidebarGroup, from source: IndexSet, to destination: Int) async {
        let groups = sidebarGroups
        let groupIds = group.bots.map(\.id)
        guard botListSortMode == .manual, groups.first(where: { $0.id == group.id })?.bots.map(\.id) == groupIds,
              source.allSatisfy({ $0 < groupIds.count }), (0...groupIds.count).contains(destination)
        else { return }
        let displayed = groups.flatMap { $0.bots.map(\.id) }
        let next = BotListOrdering.orderAfterMove(
            displayedIds: displayed,
            groupIds: groupIds,
            from: source,
            to: destination
        )
        guard next != displayed else { return }
        await saveBotListOrder(next)
    }

    private func requireBotConnection(_ generation: UUID) throws {
        guard connectionGeneration == generation, status.isConnected else {
            throw MacBotActionError.connectionChanged
        }
        try Task.checkCancellation()
    }

    public func stopActiveTurn() async {
        guard let target = composerStopTarget else { return }
        await stopActiveTurn(in: target)
    }

    func stopActiveTurn(in target: StopTarget) async {
        guard composerStopTarget == target, !Task.isCancelled else { return }
        let composer = target.composer
        switch target.source {
        case .native:
            stopNativeTurn(threadId: composer.threadId)
            return
        case .nativeQueue(let submissionID, let rowID):
            guard let queue = nativeSendQueue, let botId = nativeQueueBotID(for: composer),
                  observesNativeQueue(queue, generation: composer.generation),
                  let entry = nativeQueuedTurns[Data(composer.threadId.utf8)],
                  entry.submissionID == submissionID, Data(entry.id.utf8) == rowID else { return }
            _ = await queue.stopCurrent(botId: botId, threadId: composer.threadId, id: entry.id)
            return
        case .hosted:
            break
        }
        guard let client else { return }
        do {
            switch composer.destination {
            case .bot(let botId):
                try await client.interrupt(botId: botId, threadId: composer.threadId)
            case .room(let roomId):
                try await client.interrupt(groupId: roomId, threadId: composer.threadId)
            }
        } catch {
            print("Failed to steer turn: \(error)")
        }
    }

    // MARK: - Lifecycle Controls (BF-2497)

    private func makeLifecycleClient() -> MacLifecycleClient {
        MacLifecycleClient(host: host, port: port, policyStore: policyStore)
    }

    public func refreshLifecycleSettings() async {
        let generation = connectionGeneration
        let lifecycleClient = makeLifecycleClient()
        guard let fetched = try? await lifecycleClient.fetchLifecycleSettings() else { return }
        guard connectionGeneration == generation, !Task.isCancelled else { return }
        // A grant the harness did not report stays unknown, so the next save
        // never writes back a `false` the app never read.
        var merged = fetched
        if merged.allowRemoteDesktopLaunch == nil {
            merged.allowRemoteDesktopLaunch = lifecycleSettings.allowRemoteDesktopLaunch
        }
        lifecycleSettings = merged
        await mirrorDesktopLaunchGate()
    }

    public func saveLifecycleSettings(_ settings: MacLifecycleSettings) async {
        let previous = lifecycleSettings
        let result = await makeLifecycleClient().saveLifecycleSettings(settings, restoring: previous)
        switch result {
        case .saved(let saved):
            lifecycleSettings = saved
            lifecycleErrorMessage = nil
            await mirrorDesktopLaunchGate()
        case .failed(let restored, let message):
            // The write was rejected, so the toggles go back to the last value
            // the harness actually accepted.
            lifecycleSettings = restored
            lifecycleErrorMessage = message
            NSLog("Failed to save lifecycle settings: %@", message)
        }
    }

    // MARK: - Desktop Launch (BF-2690)

    /// Keeps the native companion listener's `POST /api/desktop/open` gate on
    /// the grant the owner set in Mac settings, so the phone's "Open on Mac"
    /// is refused by the native route exactly when those settings disable it.
    /// A grant the harness never reported stays closed.
    private func mirrorDesktopLaunchGate() async {
        await nativeListenerBackend.setAllowRemoteDesktopLaunch(
            lifecycleSettings.nativeDesktopLaunchAllowed
        )
    }

    // MARK: - Server Status & Local VM Controls (BF-2688, Decision 1 Option C)

    /// The message when the control routes must not be asked at all.
    private static let controlClientUnavailableMessage =
        "The server controls answer only to the harness on this Mac."

    /// The control-status client — and only for this Mac's loopback harness.
    ///
    /// The routes it calls answer only to the loopback and carry no token, so
    /// a remote server must never be asked them:  an unauthenticated start or
    /// stop POST sent to a remote address would be both refused and wrong.
    /// `nil` means the connection is not loopback, or the endpoint is
    /// malformed, and the caller says so instead of guessing.
    private func makeControlStatusClient() -> MacControlStatusClient? {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isLoopback = normalized == "localhost"
            || normalized == "::1"
            || normalized == "[::1]"
            || normalized.hasPrefix("127.")
        guard isLoopback else { return nil }
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let formattedHost = trimmedHost.contains(":") && !trimmedHost.hasPrefix("[")
            ? "[\(trimmedHost)]"
            : trimmedHost
        guard let baseURL = URL(string: "http://\(formattedHost):\(port)") else { return nil }
        return MacControlStatusClient(baseURL: baseURL)
    }

    /// Reads the harness status once per connection, the same cadence the
    /// other lifecycle reads keep — but detached from them, because the
    /// harness asks its container runtime about every VM before it answers,
    /// and a slow answer must not hold up the event stream.  A failed read
    /// keeps the last known state beside the reason, so a section that
    /// answered a moment ago does not blank out because one request did.
    public func refreshControlStatus() async {
        guard !isRefreshingControlStatus else { return }
        isRefreshingControlStatus = true
        defer { isRefreshingControlStatus = false }
        //  launchd is asked first, before anything that can return early.  The
        //  offer's third fact has to be current even when the endpoint is
        //  refused or the read is cancelled, which is exactly the state a
        //  server that is down leaves behind.
        await refreshInstalledServerState()
        guard let client = makeControlStatusClient() else {
            controlStatus = nil
            controlStatusError = Self.controlClientUnavailableMessage
            controlPresence = .unknown
            return
        }
        let generation = connectionGeneration
        do {
            let status = try await client.fetchStatus()
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            controlStatus = status
            controlStatusError = nil
            controlPresence = .answering
        } catch {
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            controlStatusError = error.localizedDescription
            controlPresence = MacServerPresence.after(status: controlStatus, error: error as? MacControlStatusError)
        }
    }

    /// Reads the installed LaunchAgent's state from launchd (BF-2700).
    ///
    /// A fresh connection asks so the start control is offerable from the
    /// first look, not only after a status read that may never come while the
    /// harness is down.
    public func refreshInstalledServerState() async {
        let state = await serverLaunchController.installedServerState()
        guard !Task.isCancelled else { return }
        installedServerState = state
        // BF-2705: a harness found uninstalled after the window connected
        // (or failed to) moves This Mac's chat onto the native engine.  Only
        // while This Mac is the host shown (BF-2721) and only once launch has
        // chosen its route: a server's window is never replaced by this.
        if harnessIsUninstalled, !isNativeConnection, !launchRoutePending,
           servers.connectedRecordID == HostRecord.localID {
            connect()
        }
    }

    /// Starts the shared Local VM from Settings or the menu.
    public func startSharedVM() async {
        await runVMAction { try await $0.startSharedVM() }
    }

    /// Recreates and starts the shared Local VM with current workspace ACLs and config.
    public func restartSharedVM() async {
        await runVMAction { try await $0.restartSharedVM() }
    }

    /// Stops every Local VM the harness manages.
    public func stopLocalVMs() async {
        await runVMAction { try await $0.stopLocalVMs() }
    }

    /// Starts the shared Remote / Cloud VM from Settings or the menu.
    public func startSharedRemoteVM() async {
        await runVMAction { try await $0.startSharedRemoteVM() }
    }

    /// Restarts the shared Remote / Cloud VM from Settings or the menu.
    public func restartSharedRemoteVM() async {
        await runVMAction { try await $0.restartSharedRemoteVM() }
    }

    /// Stops every Remote / Cloud VM the harness manages.
    public func stopRemoteVMs() async {
        await runVMAction { try await $0.stopRemoteVMs() }
    }

    /// Fetches `/api/vps-computer` for the currently shown host (local Mac or remote server).
    public func refreshRemoteVmStatus() async {
        guard let client, !isRefreshingRemoteVm else { return }
        isRefreshingRemoteVm = true
        defer { isRefreshingRemoteVm = false }
        let generation = connectionGeneration
        do {
            let status = try await client.fetchRemoteVmStatus()
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            remoteVmStatus = status
            remoteVmError = nil
        } catch {
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            remoteVmError = error.localizedDescription
        }
    }

    /// Runs `provision`, `start`, `restart`, `stop`, or `remove` on `/api/vps-computer/:action`
    /// on whichever host is currently shown.
    public func runRemoteVmAction(_ action: String) async {
        guard let client, !isControllingRemoteVm else { return }
        isControllingRemoteVm = true
        defer { isControllingRemoteVm = false }
        remoteVmError = nil
        remoteVmActionMessage = nil
        let generation = connectionGeneration
        do {
            let status = try await client.performRemoteVmAction(action)
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            remoteVmStatus = status
            switch action {
            case "provision":
                remoteVmActionMessage = status.ready == true ? "Remote VM created and started." : "Remote VM provisioned."
            case "start":
                remoteVmActionMessage = status.ready == true ? "Remote VM started." : "Start requested."
            case "restart":
                remoteVmActionMessage = status.ready == true ? "Remote VM restarted." : "Restart requested."
            case "stop":
                remoteVmActionMessage = "Remote VM stopped."
            case "remove":
                remoteVmActionMessage = "Remote VM removed."
            default:
                remoteVmActionMessage = nil
            }
            await refreshControlStatus()
        } catch {
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            remoteVmError = error.localizedDescription
        }
    }

    /// Fetches `/api/local-computer` for the currently shown host (local Mac or remote server).
    public func refreshLocalVmStatus() async {
        guard let client, !isRefreshingLocalVm else { return }
        isRefreshingLocalVm = true
        defer { isRefreshingLocalVm = false }
        let generation = connectionGeneration
        do {
            let status = try await client.fetchLocalVmStatus()
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            localVmStatus = status
            localVmError = nil
        } catch {
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            localVmError = error.localizedDescription
        }
    }

    /// Runs `run`, `start`, `restart`, `stop`, or `remove` on `/api/local-computer/:action`
    /// on whichever host is currently shown.
    public func runLocalVmAction(_ action: String) async {
        guard let client, !isControllingLocalVm else { return }
        isControllingLocalVm = true
        defer { isControllingLocalVm = false }
        localVmError = nil
        localVmActionMessage = nil
        let generation = connectionGeneration
        do {
            let status = try await client.performLocalVmAction(action)
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            localVmStatus = status
            switch action {
            case "run":
                localVmActionMessage = status.ready == true ? "Local VM created and started." : "Local VM created."
            case "start":
                localVmActionMessage = status.ready == true ? "Local VM started." : "Start requested."
            case "restart":
                localVmActionMessage = status.ready == true ? "Local VM restarted." : "Restart requested."
            case "stop":
                localVmActionMessage = "Local VM stopped."
            case "remove":
                localVmActionMessage = "Local VM removed."
            default:
                localVmActionMessage = nil
            }
            await refreshControlStatus()
        } catch {
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            localVmError = error.localizedDescription
        }
    }

    /// Updates `localVm.allowMacSsh` (and optional host alias) on the shown host.
    @discardableResult
    public func setMacSshEnabled(_ enabled: Bool, alias: String? = nil) async -> Bool {
        guard let client else { return false }
        let generation = connectionGeneration
        do {
            _ = try await client.setMacSsh(enabled: enabled, alias: alias)
            guard connectionGeneration == generation, !Task.isCancelled else { return false }
            await refreshLocalVmStatus()
            localVmError = nil
            return true
        } catch {
            guard connectionGeneration == generation, !Task.isCancelled else { return false }
            localVmError = error.localizedDescription
            return false
        }
    }

    private func runVMAction(_ action: @Sendable (MacControlStatusClient) async throws -> String) async {
        guard !isControllingVM else { return }
        isControllingVM = true
        defer { isControllingVM = false }
        guard let client = makeControlStatusClient() else {
            controlStatusError = Self.controlClientUnavailableMessage
            return
        }
        let generation = connectionGeneration
        do {
            let note = try await action(client)
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            vmActionMessage = note
            controlStatusError = nil
            await refreshControlStatus()
        } catch {
            guard connectionGeneration == generation, !Task.isCancelled else { return }
            vmActionMessage = nil
            controlStatusError = error.localizedDescription
        }
    }

    // MARK: - Start Server (BF-2700)

    /// Whether the Start Server control may be used, and when it may not, the
    /// one sentence that says why.
    ///
    /// `nil` means it is offered.  The three facts are the ones the control's
    /// own fence asks for:  the wrapper can be started through the policy,
    /// nothing answered on the harness port, and the job is installed without
    /// a live process behind the label.  Anything not yet known is a sentence
    /// that says to look again, never an offer.
    public var startServerRefusal: String? {
        guard !isStartingServer else {
            return "The server is starting.\u{00A0} Wait for it to settle."
        }
        return MacServerLaunchController.startRefusal(
            policySupported: supportsStartupPolicy,
            presence: controlPresence,
            installedState: installedServerState
        )
    }

    /// The last start outcome, while it still describes this server.
    ///
    /// Nil once the presence has moved since the outcome was recorded, so a
    /// success cannot sit over a server that has since stopped, and a refusal
    /// cannot outlive the state it explained.
    public var startServerDisplayMessage: String? {
        guard serverStartMessagePresence == controlPresence else { return nil }
        return serverStartMessage
    }

    /// Starts the installed harness LaunchAgent and reports what happened.
    ///
    /// The app does not start the harness itself:  launchd runs the installed
    /// wrapper, and this asks launchd for that one job.  It is refused before
    /// it begins whenever `startServerRefusal` is a sentence, so a control
    /// that is greyed out can never start something the fence would not.
    public func startServer() async {
        guard !isStartingServer else { return }
        if let refusal = startServerRefusal {
            serverStartMessage = refusal
            serverStartMessagePresence = controlPresence
            return
        }
        isStartingServer = true
        defer { isStartingServer = false }
        do {
            let outcome = try await serverLaunchController.startServerAndSettle()
            serverStartMessage = outcome.message
            //  The status read follows the start itself:  a process behind the
            //  label proves launchd took the request, and only the harness
            //  answering proves it is up.  That read also asks launchd for the
            //  installed state, so one start lists the label once.
            await refreshControlStatus()
            //  The outcome is tied to the presence the reads above settled on:
            //  a start that moved the port from refused to answering keeps the
            //  sentence that says so, and a presence that moves later still
            //  hides it.
            serverStartMessagePresence = controlPresence
        } catch {
            serverStartMessage = error.localizedDescription
            installedServerState = await serverLaunchController.installedServerState()
            serverStartMessagePresence = controlPresence
        }
    }

    // MARK: - Startup Policy (BF-2688, Decision 1 Option C)

    /// Reads the startup policy from the data directory's markers.
    ///
    /// File reads, no harness round-trip, so this runs alongside the other
    /// per-connection refreshes and after every change.
    public func refreshStartupPolicy() {
        startupPolicy = startupPolicyStore.loginPolicy()
        supportsStartupPolicy = startupPolicyStore.supportsPolicy()
    }

    /// Sets "Start Server At Login" and records the boot session with it.
    ///
    /// A wrapper that predates the policy is refused with its own reason
    /// instead of writing markers the wrapper would ignore, and a failed
    /// write leaves the toggle on the value the data directory still holds.
    public func setStartsAtLogin(_ enabled: Bool) {
        guard supportsStartupPolicy else {
            startupPolicyErrorMessage = MacStartupPolicyError.updateRequired.localizedDescription
            startupPolicy = startupPolicyStore.loginPolicy()
            return
        }
        do {
            let bootSession = try startupPolicyStore.readBootSession()
            try startupPolicyStore.setStartsAtLogin(enabled, bootSession: bootSession)
            startupPolicy = startupPolicyStore.loginPolicy()
            startupPolicyErrorMessage = nil
        } catch {
            startupPolicy = startupPolicyStore.loginPolicy()
            startupPolicyErrorMessage = error.localizedDescription
        }
    }

    public func shutDownServerAndLocalVM() async {
        guard !isShuttingDownServer else { return }
        isShuttingDownServer = true
        defer { isShuttingDownServer = false }

        triggerCuaEmergencyStop()
        let lifecycleClient = makeLifecycleClient()
        switch await lifecycleClient.performDeliberateShutdown() {
        case .stopped:
            didDeliberatelyStopServer = true
            disconnect()
            status = .disconnected
        case .failed(let message):
            // A failed shutdown must not leave the deliberate-stop marker behind:
            // the harness is still running, and the marker would make the launchd
            // wrapper treat it as deliberately stopped forever.
            NSLog("Server shutdown failed: %@", message)
            status = .failed("Shutdown error: \(message)")
        }
    }

    /// Applies the exit policy when the desktop window closes.
    ///
    /// The Settings toggle reads "Keep Server Running When Window Closes", and
    /// closing the SwiftUI window does not terminate the app, so the policy has
    /// to be evaluated here as well as on termination.
    public func handleWindowClose() async {
        await applyExitPolicy(for: .mainWindowClosed)
    }

    /// Applies the exit policy when the app terminates.
    ///
    /// The native engine graph drains first, inside its bounded window, so
    /// in-flight turns settle or are stopped and flushed before the listener
    /// socket closes and the harness shuts down.
    public func handleAppTermination() async {
        triggerCuaEmergencyStop()
        await drainNativeEnginesForTermination()
        await applyExitPolicy(for: .appTerminating)
    }

    // MARK: - Phone Settings (BF-2652)
    //
    // Thin delegates to the concrete listener backend for the Settings >
    // Phone tab. They never change bind, power, or credential policy: the
    // toggle stays on `setCompanionListenerEnabled` above.

    public func openPhonePairingWindow() async -> NativePairingWindow? {
        await nativeListenerBackend.openPairingWindow()
    }

    public func closePhonePairingWindow() async {
        await nativeListenerBackend.closePairingWindow()
    }

    public func activePhonePairingWindow() async -> NativePairingWindow? {
        await nativeListenerBackend.activePairingWindow()
    }

    public func pairedPhones() async -> [PairedDevice] {
        await nativeListenerBackend.pairedDevices()
    }

    public func revokePairedPhone(id: String) async -> Bool {
        await nativeListenerBackend.revokeDevice(id: id)
    }

    public func phoneAdvertisement() async -> CompanionEndpointAdvertisement {
        await nativeListenerBackend.currentAdvertisement()
    }

    /// Loads the whole Phone tab snapshot through the same loader the
    /// contract tests exercise, so the tested path is the shipped path.
    public func loadPhoneSnapshot() async -> PhoneSettingsSnapshot {
        await PhoneSettingsSnapshotLoader(backend: nativeListenerBackend).loadConsistent()
    }

    private func applyExitPolicy(for event: CompanionListenerExitEvent) async {
        let persist = policyStore.readPersistOnExit() ?? lifecycleSettings.persistOnExit
        // The native listener reads the setting the same way the harness
        // shutdown does: it stays up through a window close that keeps the
        // server running, and stops when the server is shut down or the app
        // quits.
        await companionListener.applyExitPolicy(event, persistOnExit: persist)
        guard MacLifecycleClient.evaluateQuitAction(persistOnExit: persist) == .shutDownServerAndVM else {
            return
        }
        guard !didDeliberatelyStopServer else { return }
        await shutDownServerAndLocalVM()
    }

    // MARK: - CUA Stream & Emergency Safety Stop Controls (BF-2499)

    public func triggerCuaEmergencyStop() {
        _ = MacCuaDriver.shared.emergencyStop()
        permissionMonitor.stopMonitoring()
        if isCuaStreaming {
            stopCuaStreaming(updateStatusMessage: false)
        }
        setCuaStatus(.emergencyStopActivated)
    }

    public func toggleCuaStreaming() {
        if isCuaStreaming {
            stopCuaStreaming()
        } else {
            startCuaStreaming()
        }
    }

    public func startCuaStreaming() {
        let monitor = permissionMonitor
        Task { [weak self] in
            guard let self else { return }
            do {
                MacCuaDriver.shared.resetEmergencyStop()
                self.cuaStatusState.reset()
                self.cuaRevocationBanner = nil
                self.setCuaStatus(.starting)

                monitor.startMonitoring { [weak self] permissionState in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.isCuaStreaming = false
                        self.cuaPixelBuffer = nil
                        self.cuaRevocationBanner = permissionState.bannerMessage
                        self.setCuaStatus(.screenRecordingPermissionNeeded)
                    }
                }

                try await ScreenStreamActor.shared.startStreaming(
                    onStreamStoppedWithError: { [weak self] error in
                        let permissionState = monitor.notifyStreamStoppedWithError(error)
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            self.isCuaStreaming = false
                            self.cuaPixelBuffer = nil
                            switch permissionState {
                            case .authorized:
                                // A benign capture failure is not a lost
                                // permission, so no revocation banner is shown.
                                self.cuaRevocationBanner = nil
                                self.setCuaStatus(.streamStopped)
                            case .missingPermissions, .revoked:
                                self.cuaRevocationBanner = permissionState.bannerMessage
                                self.setCuaStatus(.screenRecordingPermissionNeeded)
                            }
                        }
                    },
                    onFrame: { [weak self] buffer in
                        Task { @MainActor [weak self] in
                            self?.cuaPixelBuffer = buffer
                        }
                    }
                )
                self.isCuaStreaming = true
                self.setCuaStatus(.liveDesktopShared)
            } catch {
                NSLog("CUA stream error: %@", error.localizedDescription)
                monitor.stopMonitoring()
                let hasScreenRecording = MacCuaDriver.shared.checkPermissions().hasScreenRecording
                if let streamError = error as? ScreenStreamError {
                    switch streamError {
                    case .notAuthorized:
                        self.setCuaStatus(.screenRecordingPermissionNeeded)
                    case .noDisplayFound:
                        self.setCuaStatus(.noDisplayAvailable)
                    case .streamInitializationFailed, .captureFailed:
                        self.setCuaStatus(
                            hasScreenRecording ? .liveCaptureUnavailable : .screenRecordingPermissionNeeded
                        )
                    }
                } else {
                    self.setCuaStatus(
                        hasScreenRecording ? .liveCaptureUnavailable : .screenRecordingPermissionNeeded
                    )
                }
                if !hasScreenRecording {
                    self.cuaRevocationBanner = CuaPermissionState.missingPermissions(
                        missingScreenRecording: true,
                        missingAccessibility: !MacCuaDriver.shared.checkPermissions().hasAccessibility
                    ).bannerMessage
                }
                self.isCuaStreaming = false
            }
        }
    }

    public func stopCuaStreaming(updateStatusMessage: Bool = true) {
        permissionMonitor.stopMonitoring()
        Task {
            await ScreenStreamActor.shared.stopStreaming()
            isCuaStreaming = false
            cuaPixelBuffer = nil
            if updateStatusMessage {
                setCuaStatus(.streamStopped)
            }
        }
    }

    /// Records a CUA inspector status update.
    ///
    /// The emergency-stop confirmation is sticky, so the asynchronous
    /// "stream stopped" update that lands right after an emergency stop cannot
    /// replace the safety message the operator just triggered.
    func contextCommands(botId: String, threadId: String) async -> [ContextMeterMath.Command]? {
        guard let client else { return nil }
        return try? await client.contextCommands(botId: botId, threadId: threadId, surface: "desktop")
    }

    func catalogWindow(instanceId: String, model: String) -> Int? {
        modelWindows["\(instanceId)\u{1e}\(model)"]
    }

    func refreshModelWindows() async {
        guard let client else { return }
        let generation = connectionGeneration
        guard let list = try? await client.instanceList(),
              generation == connectionGeneration, !Task.isCancelled else { return }
        var next: [String: Int] = [:]
        var kinds: [String: String] = [:]
        for instance in list.instances {
            if !instance.driverKind.isEmpty {
                kinds[instance.instanceId] = instance.driverKind
            }
            for option in instance.models.options {
                if let window = option.contextWindow, window > 0 {
                    next["\(instance.instanceId)\u{1e}\(option.id)"] = window
                }
            }
        }
        modelWindows = next
        instanceDriverKinds = kinds
        modelInstances = list.instances
    }

    /// Nil means compact started.  A string is the reason it did not.
    func compactSession(botId: String, commandId: String, threadId: String) async -> String? {
        guard let client else { return ContextMeterMath.unavailable }
        do {
            try await client.runContextCommand(botId: botId, id: commandId, threadId: threadId, surface: "desktop")
            return nil
        } catch {
            let message = (error as? LocalizedError)?.errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let message, !message.isEmpty { return message }
            return ContextMeterMath.unavailable
        }
    }

    private func setCuaStatus(_ status: MacCuaStatus) {
        cuaStatusState.record(status)
        cuaStatusMessage = cuaStatusState.current?.message
    }

    public func refreshVoices() async {
        guard let client else { return }
        if let fetched = try? await client.voices() {
            availableVoices = fetched
        }
    }

    public func setDefaultVoice(_ voiceId: String) async {
        guard let client else { return }
        _ = try? await client.updateDefaultVoice(voiceId)
    }

    public func refreshCostTotals() async {
        guard let runtime = nativeRuntimeBox.runtime else { return }
        costTotals = await runtime.costLedger.totals()
    }

    public func refreshFaultBanners() async {
        guard let runtime = nativeRuntimeBox.runtime else { return }
        activeFaultBanners = await runtime.faultBanners.activeBanners()
    }

    public func dismissFaultBanner(id: String) async {
        guard let runtime = nativeRuntimeBox.runtime else { return }
        _ = await runtime.faultBanners.acknowledge(id: id)
        activeFaultBanners = await runtime.faultBanners.activeBanners()
    }

    @discardableResult
    public func exportDiagnosticsReport(to url: URL) throws -> URL {
        return try DiagnosticsReporter.exportDiagnostics(
            to: url,
            appInfo: [
                "version": capabilities.versionStamp,
                "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            ],
            configSummary: [
                "connectedToServer": shownHost.isServer,
                "botCount": state.bots.count,
                "modelInstanceCount": modelInstances.count,
            ]
        )
    }

    public func isAllowedPackageLink(_ rawUrl: String) -> Bool {
        PackageLinkAllowlist.packageUrlFromDeepLink(rawUrl) != nil
    }
}

// MARK: - Fleet Search

extension MacSession {
    struct FleetSearchTarget: Equatable, Identifiable {
        let generation: UUID
        let host: MacComposerHost
        var id: UUID { generation }
    }

    struct FleetSearchPresentation: Identifiable {
        let id = UUID()
        let target: FleetSearchTarget
        let isQuickSwitcher: Bool
    }

    struct FleetSearchMatch: Identifiable {
        let id = UUID()
        let target: ComposerTarget
        let hit: SearchHit
        let messages: [Message]
    }

    var fleetSearchTarget: FleetSearchTarget? {
        guard status.isConnected, let composerHost,
              (nativeChat != nil && nativeStore != nil) || harnessClient != nil else { return nil }
        return FleetSearchTarget(generation: connectionGeneration, host: composerHost)
    }

    var canPresentFleetSearch: Bool {
        fleetSearchTarget != nil && fleetSearchPresentation == nil && !isPresentingChatFiles
    }

    func presentFleetSearch(asQuickSwitcher: Bool = false) {
        guard canPresentFleetSearch, let target = fleetSearchTarget else { return }
        fleetSearchPresentation = .init(target: target, isQuickSwitcher: asQuickSwitcher)
    }

    func selectSidebarBotFromKeyboard(_ id: String, on connection: FleetSearchTarget) {
        guard canUseMainWindowKeyboardShortcuts, composerVoiceTarget == nil,
              fleetSearchPresentation == nil,
              selectedBotId?.utf8.elementsEqual(id.utf8) != true else { return }
        openFleetSearchChat(.bot(id), target: connection)
    }

    func namedFleetChats(matching query: String, target: FleetSearchTarget) -> [MacFleetSearchOrder.Chat] {
        guard fleetSearchTarget == target else { return [] }
        return MacFleetSearchOrder.chats(in: state, matching: query)
    }

    func searchFleetMessages(_ query: String, target: FleetSearchTarget) async throws -> [SearchHit] {
        try Task.checkCancellation()
        guard fleetSearchTarget == target else { throw CancellationError() }
        guard query.count >= 2, query.utf8.count <= 512 else { return [] }
        let hits: [SearchHit]
        if target.host == .nativeThisMac, let nativeStore {
            hits = try await NativeDesktopFleetSource(database: nativeStore).searchFleet(query, limit: 40)
        } else if let harnessClient {
            hits = try await harnessClient.search(query, limit: 40)
        } else {
            throw ConversationFindError.disconnected
        }
        try Task.checkCancellation()
        guard fleetSearchTarget == target else { throw CancellationError() }
        return MacFleetSearchOrder.uniqueMessages(hits).filter { ownsFleetSearchHit($0, target: target) }
    }

    func ownsFleetSearchHit(_ hit: SearchHit, target: FleetSearchTarget) -> Bool {
        fleetSearchTarget == target && fleetSearchConversation(for: hit, target: target) != nil
    }

    func fleetSearchContext(_ hit: SearchHit, target: FleetSearchTarget) async throws -> FleetSearchMatch {
        try Task.checkCancellation()
        guard fleetSearchTarget == target else { throw CancellationError() }
        guard let conversation = fleetSearchConversation(for: hit, target: target) else {
            throw ConversationFindError.missingMessage
        }
        let page: ThreadPage
        if target.host == .nativeThisMac, let nativeChat {
            page = try await nativeChat.transcript(threadId: hit.threadId, around: hit.messageId, limit: 25)
        } else if let harnessClient {
            page = try await harnessClient.messages(threadId: hit.threadId, around: hit.messageId, limit: 25)
        } else {
            throw ConversationFindError.disconnected
        }
        try Task.checkCancellation()
        guard fleetSearchTarget == target else { throw CancellationError() }
        guard fleetSearchConversation(for: hit, target: target) == conversation,
              page.messages.filter({ $0.id.utf8.elementsEqual(hit.messageId.utf8) }).count == 1 else {
            throw ConversationFindError.missingMessage
        }
        return FleetSearchMatch(target: conversation, hit: hit, messages: page.messages)
    }

    @discardableResult
    func openFleetSearchChat(_ id: SidebarSelection, target: FleetSearchTarget) -> Bool {
        guard fleetSearchTarget == target else { return false }
        let threadID: String
        switch id {
        case .bot(let id):
            guard let bot = state.bots.first(where: { $0.id.utf8.elementsEqual(id.utf8) }) else { return false }
            threadID = bot.threadId
        case .room(let id):
            guard let room = state.rooms.first(where: { $0.id.utf8.elementsEqual(id.utf8) }) else { return false }
            threadID = room.threadId
        }
        guard let conversation = fleetSearchConversation(id, threadID: threadID, target: target) else { return false }
        closeFleetSearchMatch()
        return showFleetSearchConversation(conversation)
    }

    func canOpenRoutineRunConversation(_ run: RoutineRun, on target: MacRoutineList.Target) -> Bool {
        routineRunConversation(run, on: target) != nil
    }

    @discardableResult
    func openRoutineRunConversation(_ run: RoutineRun, on target: MacRoutineList.Target) -> Bool {
        guard let conversation = routineRunConversation(run, on: target),
              showFleetSearchConversation(conversation) else { return false }
        isPresentingRoutines = false
        return true
    }

    func canOpenFleetSearchMatch(_ match: FleetSearchMatch, target: FleetSearchTarget) -> Bool {
        guard fleetSearchTarget == target, fleetSearchConversation(for: match.hit, target: target) == match.target else {
            return false
        }
        if case .room(let id) = match.target.destination {
            return state.rooms.contains {
                $0.id.utf8.elementsEqual(id.utf8) && $0.threadId.utf8.elementsEqual(match.target.threadId.utf8)
            }
        }
        return true
    }

    func openFleetSearchMatch(_ match: FleetSearchMatch, target: FleetSearchTarget) -> Bool {
        guard canOpenFleetSearchMatch(match, target: target), showFleetSearchConversation(match.target) else { return false }
        fleetSearchMatch = match
        return true
    }

    var visibleFleetSearchMatch: FleetSearchMatch? {
        guard let match = fleetSearchMatch, let target = fleetSearchTarget, match.target == composerTarget,
              canOpenFleetSearchMatch(match, target: target) else { return nil }
        return match
    }

    func closeFleetSearchMatch() { fleetSearchMatch = nil }

    var historySelection: MacConversationHistory.Selection? {
        guard let source = fleetSearchTarget else { return nil }
        return .init(host: source.host, generation: source.generation, target: composerTarget)
    }

    var historyTarget: ComposerTarget? { historySelection?.target }

    func historyDestinations(in history: MacConversationHistory, from current: ComposerTarget) -> Set<ComposerTarget> {
        guard historyTarget == current else { return [] }
        return history.eligibleDestinations(
            from: current, bots: state.bots, rooms: state.rooms, validThreadID: { Self.isTranscriptRouteID($0) }
        )
    }

    private func canRevisitConversation(_ target: ComposerTarget) -> Bool {
        guard let source = fleetSearchTarget, source.generation == target.generation,
              source.host == target.address.host else { return false }
        if case .room(let id) = target.destination {
            // The Room view can select only its current main conversation.
            guard state.rooms.contains(where: {
                $0.id.utf8.elementsEqual(id.utf8) && $0.threadId.utf8.elementsEqual(target.threadId.utf8)
            }) else { return false }
        }
        return fleetSearchConversation(target.destination, threadID: target.threadId, target: source) == target
    }

    func revisitConversation(_ target: ComposerTarget) -> Bool {
        guard canRevisitConversation(target) else { return false }
        closeFleetSearchMatch()
        return showFleetSearchConversation(target)
    }

    private func showFleetSearchConversation(_ target: ComposerTarget) -> Bool {
        if composerTarget == target { return true }
        // Opening a viewed conversation leaves the server task and stored draft in place.
        waitingThreadPin.clear()
        selectedThreadId = nil
        selection = target.destination
        if case .bot = target.destination { selectedThreadId = target.threadId }
        syncViewedThreadPin()
        return composerTarget == target
    }

    private func fleetSearchConversation(for hit: SearchHit, target: FleetSearchTarget) -> ComposerTarget? {
        guard (1...512).contains(hit.messageId.utf8.count), !hit.messageId.utf8.contains(0) else { return nil }
        let owner: SidebarSelection
        switch (hit.botId, hit.groupId) {
        case (.some(let id), nil): owner = .bot(id)
        case (nil, .some(let id)): owner = .room(id)
        default: return nil
        }
        return fleetSearchConversation(owner, threadID: hit.threadId, target: target)
    }

    private func routineRunConversation(
        _ run: RoutineRun, on target: MacRoutineList.Target
    ) -> ComposerTarget? {
        guard target.source == .harness, routineListTarget == target,
              routineList.isCurrent(run, on: target),
              let searchTarget = fleetSearchTarget,
              searchTarget.generation == target.generation,
              let threadID = run.threadId else { return nil }
        return fleetSearchConversation(.bot(run.botId), threadID: threadID, target: searchTarget)
    }

    private func fleetSearchConversation(
        _ owner: SidebarSelection, threadID: String, target: FleetSearchTarget
    ) -> ComposerTarget? {
        guard Self.isTranscriptRouteID(threadID) else { return nil }
        let botOwners = state.bots.filter { MacThreadList.lists(threadID, of: $0) }
        let roomOwners = state.rooms.filter {
            $0.threadId == threadID || $0.tasks?.contains(where: { $0.threadId == threadID }) == true
        }
        guard botOwners.count + roomOwners.count == 1 else { return nil }
        switch owner {
        case .bot(let id):
            guard let bot = botOwners.first, bot.id.utf8.elementsEqual(id.utf8), bot.hidden != true,
                  state.bots.filter({ $0.id == id }).count == 1,
                  Self.matchesFleetSearchThread(threadID, primary: bot.threadId, tasks: bot.tasks) else { return nil }
        case .room(let id):
            guard let room = roomOwners.first, room.id.utf8.elementsEqual(id.utf8),
                  state.rooms.filter({ $0.id == id }).count == 1,
                  Self.matchesFleetSearchThread(threadID, primary: room.threadId, tasks: room.tasks) else { return nil }
        }
        let address = MacComposerDraftAddress(host: target.host, destination: owner, threadId: threadID)
        return ComposerTarget(generation: target.generation, address: address)
    }

    private static func matchesFleetSearchThread(_ threadID: String, primary: String, tasks: [BotTask]?) -> Bool {
        let entries = (tasks ?? []).filter { $0.threadId == threadID }
        guard entries.count <= 1, entries.allSatisfy({ $0.threadId.utf8.elementsEqual(threadID.utf8) }) else {
            return false
        }
        if primary == threadID { return primary.utf8.elementsEqual(threadID.utf8) }
        return !entries.isEmpty
    }
}
