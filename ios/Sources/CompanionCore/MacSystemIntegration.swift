// Native macOS system integration: NSStatusItem menubar, Carbon global hotkeys,
// and time-sensitive UserNotifications (BF-2484).
//
// Follows BF-DESIGNER's exact specification:
// - Menubar icon state prioritizes `waitingForPerson` over `working`, respects
//   Reduced Motion, and renders the 12-part menu layout.
// - Two Carbon `RegisterEventHotKey` shortcuts ("Show or Hide BotFleet" and
//   "Push to Talk"), both off by default, guarded by `IsSecureEventInputEnabled()`,
//   with collision detection (`eventHotKeyExistsErr`) and Escape/Delete recording.
// - Notifications fire ONLY for the three person-blocking events (approval,
//   question, call/mention), suppress when the thread is already on screen,
//   and request permission lazily on the first blocking event rather than at launch.
import Foundation
import UserNotifications
#if os(macOS)
import AppKit
import Carbon.HIToolbox
#endif

// MARK: - 1. Menubar State & Controller

/// How often the menubar, the Dock badge, and the notification surfaces are
/// allowed to be rebuilt while a stream is running.
///
/// Streaming a reply can produce dozens of frames a second, and rebuilding the
/// surfaces for every one of them walks the whole transcript on the main
/// actor.  The policy coalesces those rebuilds into at most one per interval.
public enum MacSystemSurfaceSyncPolicy {
    /// The shortest gap between two rebuilds.
    public static let minimumInterval: TimeInterval = 0.2

    /// Whether a rebuild may run now.
    public static func shouldSync(now: Date, lastSync: Date?) -> Bool {
        guard let lastSync else { return true }
        return now.timeIntervalSince(lastSync) >= minimumInterval
    }
}

/// What a request to rebuild the system surfaces should do.
public enum MacSystemSurfaceSyncAction: Equatable, Sendable {
    /// Rebuild the surfaces now.
    case syncNow
    /// The throttle window has not passed:  rebuild once it does.
    case scheduleDeferred
}

/// The throttle state for the macOS system surfaces.
///
/// The surfaces are rebuilt on every harness frame, and a burst of frames
/// would rebuild the menubar dozens of times a second.  The throttle keeps
/// one rebuild per interval, and remembers the timestamp of the LAST
/// rebuild — including a deferred one, so a burst that ends with a deferred
/// rebuild does not immediately schedule another one.
public struct MacSystemSurfaceSyncThrottle: Equatable, Sendable {
    /// The timestamp of the last rebuild, whatever ran it.
    public private(set) var lastSync: Date?

    public init(lastSync: Date? = nil) {
        self.lastSync = lastSync
    }

    /// What a sync request should do, given the current time.
    ///
    /// A forced sync always runs now:  it is how the surfaces are rebuilt
    /// when the connection changes, and a stale menubar is worse than a
    /// redundant rebuild.
    public func action(for now: Date, force: Bool) -> MacSystemSurfaceSyncAction {
        if force { return .syncNow }
        return MacSystemSurfaceSyncPolicy.shouldSync(now: now, lastSync: lastSync)
            ? .syncNow
            : .scheduleDeferred
    }

    /// Records that the surfaces were rebuilt now.
    public mutating func recordSync(at now: Date) {
        lastSync = now
    }
}

/// The thread a menubar pick pinned.
///
/// The menubar opens a waiting bot's thread directly, so the thread is
/// pinned for the moment.  A later sidebar pick moves the selection to
/// another bot or to a room, and the pin is dropped then:  a stale pin
/// would keep the old thread on screen while the sidebar shows something
/// else.
public struct MacWaitingThreadPin: Equatable, Sendable {
    /// The pinned thread, and the bot it belongs to.
    public private(set) var threadId: String?
    public private(set) var botId: String?

    public init() {
        threadId = nil
        botId = nil
    }

    /// Pins the thread a waiting bot's pick opened.
    public mutating func pin(threadId: String, botId: String) {
        self.threadId = threadId
        self.botId = botId
    }

    /// Drops the pin.
    public mutating func clear() {
        threadId = nil
        botId = nil
    }

    /// Drops the pin when the selection moved away from the pinned bot.
    ///
    /// Returns true when the pin was dropped, so the caller knows to clear
    /// the session's selected thread as well.
    @discardableResult
    public mutating func dropIfSelectionMoved(toBotId selectedBotId: String?) -> Bool {
        guard let pinnedBotId = botId, pinnedBotId != selectedBotId else { return false }
        clear()
        return true
    }
}

/// Whether the main window is on screen and the app is in front.
///
/// The Electron app suppresses a desktop banner whenever the app has focus
/// (`document.hasFocus()`), because the chat on screen already shows the
/// card.  The Mac narrows that to the thread actually on screen, so it
/// needs both facts:  the window is on screen, and the app is active.
public enum MacMainWindowFocus {
    public static func isVisibleAndFocused(windowIsVisible: Bool, applicationIsActive: Bool) -> Bool {
        windowIsVisible && applicationIsActive
    }
}

/// Visual states for the macOS `NSStatusItem` menubar mark.
public enum MacMenubarIconState: String, Equatable, Sendable {
    /// Plain BotFleet mark when all bots are idle.
    case idle
    /// Mark with a solid filled status dot while bots are working.
    case working
    /// Mark with a pulsing attention dot when any bot needs the person.
    /// Always takes priority over `.working`.
    case waitingForPerson
    /// Slashed mark when the local or remote harness connection is lost.
    case connectionLost

    public var symbolName: String {
        switch self {
        case .idle:
            return "cpu"
        case .working:
            return "cpu.fill"
        case .waitingForPerson:
            return "bell.badge.fill"
        case .connectionLost:
            return "bolt.slash.fill"
        }
    }
}

/// One waiting bot entry displayed in the menubar menu.
public struct MacWaitingBotItem: Equatable, Identifiable, Sendable {
    public let id: String
    public let botName: String
    public let threadId: String
    /// Short sentence-case need description such as `"Approve a change"` or
    /// `"Answer a question"`.
    public let needDescription: String

    public init(id: String, botName: String, threadId: String, needDescription: String) {
        self.id = id
        self.botName = botName
        self.threadId = threadId
        self.needDescription = needDescription
    }

    public var menuTitle: String {
        "\(botName) — \(needDescription)"
    }
}

/// Semantic rows in the BotFleet menubar menu.
public enum MacMenubarMenuItem: Equatable, Sendable {
    case openBotFleet
    case separator
    case statusLine(String)
    case composeNewMessage
    case dictateMessage
    case waitingBot(MacWaitingBotItem)
    case togglePauseResumeAll(title: String, isPaused: Bool, isAvailable: Bool, unavailableReason: String)
    case settings
    case quitBotFleet

    /// Exact human-facing title for non-separator items.
    public var title: String? {
        switch self {
        case .openBotFleet:
            return "Open BotFleet"
        case .separator:
            return nil
        case .statusLine(let text):
            return text
        case .composeNewMessage:
            return "Compose New Message"
        case .dictateMessage:
            return "Dictate Message"
        case .waitingBot(let item):
            return item.menuTitle
        case .togglePauseResumeAll(let title, _, _, _):
            return title
        case .settings:
            return "Settings"
        case .quitBotFleet:
            return "Quit BotFleet"
        }
    }

    /// Whether the row does anything when it is clicked.
    ///
    /// A row that is in the menu but cannot act has to say so, because a
    /// click that changes nothing looks like a working control.
    public var isActionable: Bool {
        switch self {
        case .togglePauseResumeAll(_, _, let isAvailable, _):
            return isAvailable
        case .openBotFleet, .composeNewMessage, .dictateMessage, .waitingBot, .settings, .quitBotFleet:
            return true
        case .separator, .statusLine:
            return false
        }
    }

    /// Why a row cannot act, for the operator who clicked it.
    public var unavailableReason: String? {
        switch self {
        case .togglePauseResumeAll(_, _, let isAvailable, let reason):
            return isAvailable ? nil : reason
        case .openBotFleet, .composeNewMessage, .dictateMessage, .waitingBot, .settings, .quitBotFleet:
            return nil
        case .separator, .statusLine:
            return nil
        }
    }
}

/// Pure, testable value model for the macOS menubar status item and menu.
public struct MacMenubarState: Equatable, Sendable {
    public static let connectionLostStatusCopy = "Connection lost.  Your bots will reconnect on their own"
    public static let allBotsIdleStatusCopy = "All bots idle"

    public var isConnected: Bool
    public var workingBotCount: Int
    public var waitingBots: [MacWaitingBotItem]
    public var allBotsPaused: Bool
    public var reduceMotion: Bool

    public init(
        isConnected: Bool = true,
        workingBotCount: Int = 0,
        waitingBots: [MacWaitingBotItem] = [],
        allBotsPaused: Bool = false,
        reduceMotion: Bool = false
    ) {
        self.isConnected = isConnected
        self.workingBotCount = max(0, workingBotCount)
        self.waitingBots = waitingBots
        self.allBotsPaused = allBotsPaused
        self.reduceMotion = reduceMotion
    }

    /// Icon priority rule:
    /// 1. `.connectionLost` when disconnected.
    /// 2. `.waitingForPerson` whenever any bot is waiting for the person
    ///    (waiting ALWAYS wins over working).
    /// 3. `.working` when one or more bots are busy.
    /// 4. `.idle` otherwise.
    public var iconState: MacMenubarIconState {
        if !isConnected {
            return .connectionLost
        }
        if !waitingBots.isEmpty {
            return .waitingForPerson
        }
        if workingBotCount > 0 {
            return .working
        }
        return .idle
    }

    /// Pulsing animation is active only in `.waitingForPerson` when Reduced
    /// Motion is off.
    public var shouldPulseIcon: Bool {
        iconState == .waitingForPerson && !reduceMotion
    }

    /// Live status line in sentence case.
    public var statusLine: String {
        guard isConnected else {
            return Self.connectionLostStatusCopy
        }
        let waitingCount = waitingBots.count
        if workingBotCount == 0 && waitingCount == 0 {
            return Self.allBotsIdleStatusCopy
        }
        if workingBotCount > 0 && waitingCount > 0 {
            let workingPart = workingBotCount == 1 ? "1 bot working" : "\(workingBotCount) bots working"
            return "\(workingPart), \(waitingCount) waiting for you"
        }
        if workingBotCount > 0 {
            return workingBotCount == 1 ? "1 bot working" : "\(workingBotCount) bots working"
        }
        return waitingCount == 1 ? "1 bot waiting for you" : "\(waitingCount) bots waiting for you"
    }

    /// Swapping title for the fleet-wide pause/resume item.
    public var pauseResumeTitle: String {
        allBotsPaused ? "Resume All Bots" : "Pause All Bots"
    }

    /// Why the fleet-wide pause row cannot do anything yet.
    ///
    /// Pausing every bot is a fleet-wide behaviour change and the wake path
    /// is not allowed to change under it, so the row says so instead of
    /// pretending to pause.  It never sends a pause and never changes a wake.
    public static let pauseResumeUnavailableCopy =
        "Pausing every bot is not available yet.\u{00A0} Your bots keep running."

    /// Builds the menubar menu items in the exact specification order:
    /// 1. `"Open BotFleet"`
    /// 2. Separator
    /// 3. Live status line
    /// 4. `"Compose New Message"`
    /// 5. `"Dictate Message"`
    /// 6. Separator
    /// 7. One row per waiting bot (`botName` + need description)
    /// 8. Separator
    /// 9. `"Pause All Bots"` / `"Resume All Bots"`
    /// 10. `"Settings"`
    /// 11. Separator
    /// 12. `"Quit BotFleet"`
    public var menuItems: [MacMenubarMenuItem] {
        var items: [MacMenubarMenuItem] = [
            .openBotFleet,
            .separator,
            .statusLine(statusLine),
            .composeNewMessage,
            .dictateMessage,
            .separator,
        ]
        for waiting in waitingBots {
            items.append(.waitingBot(waiting))
        }
        items.append(.separator)
        items.append(.togglePauseResumeAll(
            title: pauseResumeTitle,
            isPaused: allBotsPaused,
            isAvailable: false,
            unavailableReason: Self.pauseResumeUnavailableCopy
        ))
        items.append(.settings)
        items.append(.separator)
        items.append(.quitBotFleet)
        return items
    }

    /// Whether the menu object has to be rebuilt for a new state.
    ///
    /// The menu rows are what the user sees and clicks, so the `NSMenu` is
    /// only rebuilt when those rows actually change.  Rebuilding it on every
    /// streamed frame churns AppKit objects and can dismiss a menu the user
    /// has open.
    public static func menuNeedsRebuild(previous: MacMenubarState, next: MacMenubarState) -> Bool {
        previous.menuItems != next.menuItems
    }

    /// Derives `MacMenubarState` from `CompanionState`.
    public static func from(
        state: CompanionState,
        isConnected: Bool,
        allBotsPaused: Bool = false,
        reduceMotion: Bool = false
    ) -> MacMenubarState {
        var workingCount = 0
        var waitingItems: [MacWaitingBotItem] = []

        for bot in state.bots where !bot.isOff {
            if bot.busy == true {
                workingCount += 1
            }
            let messages = state.messages[bot.threadId] ?? bot.messages ?? []
            if let pendingCard = MacPendingCardScanner.mostRecentPendingCard(in: messages) {
                let need = pendingCard.isPermission ? "Approve a change" : "Answer a question"
                waitingItems.append(
                    MacWaitingBotItem(
                        id: bot.id,
                        botName: bot.name,
                        threadId: bot.threadId,
                        needDescription: need
                    )
                )
            }
        }

        return MacMenubarState(
            isConnected: isConnected,
            workingBotCount: workingCount,
            waitingBots: waitingItems,
            allBotsPaused: allBotsPaused,
            reduceMotion: reduceMotion
        )
    }
}

#if os(macOS)
/// Manages the live `NSStatusItem` in the macOS system menubar.
@MainActor
public final class MacMenubarController: NSObject {
    public private(set) var currentState: MacMenubarState = MacMenubarState()
    private var statusItem: NSStatusItem?

    public var onOpenBotFleet: (() -> Void)?
    public var onComposeNewMessage: (() -> Void)?
    public var onDictateMessage: (() -> Void)?
    public var onSelectWaitingBot: ((MacWaitingBotItem) -> Void)?
    public var onTogglePauseResumeAll: (() -> Void)?
    public var onOpenSettings: (() -> Void)?
    public var onQuitBotFleet: (() -> Void)?

    public override init() {
        super.init()
    }

    public func installIfNeeded() {
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        apply(currentState)
    }

    public func apply(_ state: MacMenubarState) {
        let previous = currentState
        currentState = state
        guard let statusItem else { return }

        let isFirstApply = statusItem.menu == nil
        if previous != state || isFirstApply {
            if let button = statusItem.button {
                button.image = NSImage(
                    systemSymbolName: state.iconState.symbolName,
                    accessibilityDescription: state.statusLine
                )
                button.toolTip = state.statusLine
            }
        }

        // The menu object is only rebuilt when its rows actually change, so a
        // streamed frame never replaces a menu the user has open.
        if isFirstApply || MacMenubarState.menuNeedsRebuild(previous: previous, next: state) {
            statusItem.menu = buildNSMenu(from: state)
        }
    }

    public func buildNSMenu(from state: MacMenubarState) -> NSMenu {
        let menu = NSMenu(title: "BotFleet")
        menu.autoenablesItems = false

        for entry in state.menuItems {
            switch entry {
            case .separator:
                menu.addItem(.separator())
            case .statusLine(let text):
                let item = NSMenuItem(title: text, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            case .openBotFleet:
                let item = NSMenuItem(title: "Open BotFleet", action: #selector(handleOpenBotFleet), keyEquivalent: "")
                item.target = self
                menu.addItem(item)
            case .composeNewMessage:
                let item = NSMenuItem(title: "Compose New Message", action: #selector(handleComposeNewMessage), keyEquivalent: "n")
                item.target = self
                menu.addItem(item)
            case .dictateMessage:
                let item = NSMenuItem(title: "Dictate Message", action: #selector(handleDictateMessage), keyEquivalent: "d")
                item.target = self
                menu.addItem(item)
            case .waitingBot(let waiting):
                let item = NSMenuItem(title: waiting.menuTitle, action: #selector(handleWaitingBot(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = waiting.id
                menu.addItem(item)
            case .togglePauseResumeAll(let title, _, let isAvailable, let unavailableReason):
                //  An unavailable row is greyed out and carries the reason in
                //  its tooltip, so a click cannot look like it paused
                //  anything.
                let item = NSMenuItem(
                    title: title,
                    action: isAvailable ? #selector(handleTogglePauseResume) : nil,
                    keyEquivalent: ""
                )
                item.target = self
                item.isEnabled = isAvailable
                if !isAvailable {
                    item.toolTip = unavailableReason
                }
                menu.addItem(item)
            case .settings:
                let item = NSMenuItem(title: "Settings", action: #selector(handleOpenSettings), keyEquivalent: ",")
                item.target = self
                menu.addItem(item)
            case .quitBotFleet:
                let item = NSMenuItem(title: "Quit BotFleet", action: #selector(handleQuitBotFleet), keyEquivalent: "q")
                item.target = self
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func handleOpenBotFleet() { onOpenBotFleet?() }
    @objc private func handleComposeNewMessage() { onComposeNewMessage?() }
    @objc private func handleDictateMessage() { onDictateMessage?() }
    @objc private func handleTogglePauseResume() { onTogglePauseResumeAll?() }
    @objc private func handleOpenSettings() { onOpenSettings?() }
    @objc private func handleQuitBotFleet() {
        if let onQuitBotFleet {
            onQuitBotFleet()
        } else {
            NSApplication.shared.terminate(nil)
        }
    }

    @objc private func handleWaitingBot(_ sender: NSMenuItem) {
        guard let botId = sender.representedObject as? String,
              let item = currentState.waitingBots.first(where: { $0.id == botId }) else { return }
        onSelectWaitingBot?(item)
    }
}
#endif

// MARK: - 2. Global Hotkeys (Carbon RegisterEventHotKey)

/// The two global shortcuts supported by BotFleet on macOS.
public enum MacGlobalHotkeyAction: String, CaseIterable, Codable, Hashable, Sendable {
    case showOrHideBotFleet
    case pushToTalk

    /// Exact human-facing label in Settings -> Keyboard Shortcuts.
    public var displayTitle: String {
        switch self {
        case .showOrHideBotFleet:
            return "Show or Hide BotFleet"
        case .pushToTalk:
            return "Push to Talk"
        }
    }

    public var carbonHotKeyID: UInt32 {
        switch self {
        case .showOrHideBotFleet: return 1
        case .pushToTalk: return 2
        }
    }

    /// The action a Carbon `kEventHotKeyPressed` event belongs to.
    public init?(carbonHotKeyId: UInt32) {
        if carbonHotKeyId == MacGlobalHotkeyAction.showOrHideBotFleet.carbonHotKeyID {
            self = .showOrHideBotFleet
        } else if carbonHotKeyId == MacGlobalHotkeyAction.pushToTalk.carbonHotKeyID {
            self = .pushToTalk
        } else {
            return nil
        }
    }
}

/// Key code + Carbon modifier mask for a global shortcut.
public struct MacKeyCombo: Codable, Equatable, Hashable, Sendable {
    public var keyCode: UInt32
    public var carbonModifiers: UInt32

    public init(keyCode: UInt32, carbonModifiers: UInt32) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
    }
}

/// Binding state for one global shortcut.  Both shortcuts default to off (`isEnabled == false`, `keyCombo == nil`).
public struct MacHotkeyBinding: Codable, Equatable, Sendable {
    public let action: MacGlobalHotkeyAction
    public var isEnabled: Bool
    public var keyCombo: MacKeyCombo?

    public init(action: MacGlobalHotkeyAction, isEnabled: Bool = false, keyCombo: MacKeyCombo? = nil) {
        self.action = action
        self.isEnabled = isEnabled
        self.keyCombo = keyCombo
    }
}

/// State of the Settings shortcut recorder control.
public enum MacShortcutRecorderState: Equatable, Sendable {
    case idle
    case recording(MacGlobalHotkeyAction)
}

/// Result of attempting to register a Carbon hotkey with the window server.
public enum MacCarbonRegistrationStatus: Equatable, Sendable {
    case success
    case conflict
    case failure(Int32)
}

/// Manages global shortcuts via Carbon `RegisterEventHotKey` (requiring no
/// Input Monitoring TCC permission), enforces the secure event input guard,
/// and drives the Settings shortcut recorder state machine.
public final class MacGlobalHotkeyManager: @unchecked Sendable {
    /// Exact inline error copy when `RegisterEventHotKey` reports `eventHotKeyExistsErr`.
    public static let shortcutCollisionCopy = "That shortcut is used by another app.  Choose a different one."

    /// Virtual key codes for Escape and Delete on macOS.
    public static let escapeKeyCode: UInt32 = 53
    public static let deleteKeyCode: UInt32 = 51
    public static let forwardDeleteKeyCode: UInt32 = 117

    public private(set) var bindings: [MacGlobalHotkeyAction: MacHotkeyBinding]
    public private(set) var recorderState: MacShortcutRecorderState = .idle
    public private(set) var inlineCollisionError: String?
    public private(set) var triggeredHistory: [MacGlobalHotkeyAction] = []

    private let secureInputProvider: () -> Bool
    /// A nil registrar means the built-in Carbon registrar, which talks to the
    /// window server for real.  It is optional so the manager never has to
    /// capture itself before it is fully initialized.
    private var carbonRegistrar: ((MacGlobalHotkeyAction, MacKeyCombo) -> MacCarbonRegistrationStatus)?
    /// A nil unregistrar means the built-in Carbon unregistration.
    private var carbonUnregistrar: ((MacGlobalHotkeyAction) -> Void)?
    private var occupiedSystemCombos: Set<MacKeyCombo> = []

    #if os(macOS)
    private var hotKeyRefs: [MacGlobalHotkeyAction: EventHotKeyRef] = [:]
    private var carbonEventHandler: EventHandlerRef?
    #endif

    public init(
        secureInputProvider: (() -> Bool)? = nil,
        carbonRegistrar: ((MacGlobalHotkeyAction, MacKeyCombo) -> MacCarbonRegistrationStatus)? = nil,
        carbonUnregistrar: ((MacGlobalHotkeyAction) -> Void)? = nil
    ) {
        // Both hotkeys MUST be off by default until enabled in Settings -> Keyboard Shortcuts.
        self.bindings = [
            .showOrHideBotFleet: MacHotkeyBinding(action: .showOrHideBotFleet, isEnabled: false, keyCombo: nil),
            .pushToTalk: MacHotkeyBinding(action: .pushToTalk, isEnabled: false, keyCombo: nil),
        ]

        if let secureInputProvider {
            self.secureInputProvider = secureInputProvider
        } else {
            #if os(macOS)
            self.secureInputProvider = { IsSecureEventInputEnabled() }
            #else
            self.secureInputProvider = { false }
            #endif
        }

        // A nil registrar means the built-in Carbon registrar:  a shortcut
        // that reports success without ever being registered with the window
        // server is a shortcut that never fires.
        self.carbonRegistrar = carbonRegistrar
        self.carbonUnregistrar = carbonUnregistrar
    }

    /// Marks a key combo as already claimed by another app (or tests Carbon
    /// `eventHotKeyExistsErr` collision handling deterministically).
    public func setSystemOccupiedCombos(_ combos: Set<MacKeyCombo>) {
        occupiedSystemCombos = combos
    }

    public func binding(for action: MacGlobalHotkeyAction) -> MacHotkeyBinding {
        bindings[action] ?? MacHotkeyBinding(action: action, isEnabled: false, keyCombo: nil)
    }

    /// Starts recording the next key combo for `action` in Settings -> Keyboard Shortcuts.
    public func beginRecording(for action: MacGlobalHotkeyAction) {
        inlineCollisionError = nil
        recorderState = .recording(action)
    }

    /// Processes a key press while the shortcut recorder is active:
    /// - `Escape` cancels recording without modifying the current binding.
    /// - `Delete` (or Forward Delete) clears the shortcut back to off.
    /// - Any other key combo attempts registration; on collision (`eventHotKeyExistsErr`),
    ///   surfaces `"That shortcut is used by another app.  Choose a different one."`.
    @discardableResult
    public func handleRecordedKey(
        keyCode: UInt32,
        carbonModifiers: UInt32,
        isEscape: Bool = false,
        isDelete: Bool = false
    ) -> Bool {
        guard case .recording(let action) = recorderState else {
            return false
        }

        if isEscape || (keyCode == Self.escapeKeyCode && carbonModifiers == 0) {
            recorderState = .idle
            return false
        }

        if isDelete || ((keyCode == Self.deleteKeyCode || keyCode == Self.forwardDeleteKeyCode) && carbonModifiers == 0) {
            clearShortcut(for: action)
            recorderState = .idle
            return true
        }

        let combo = MacKeyCombo(keyCode: keyCode, carbonModifiers: carbonModifiers)

        // Check conflict with another app or with the other BotFleet hotkey.
        let conflictsWithOtherAction = bindings.values.contains {
            $0.action != action && $0.isEnabled && $0.keyCombo == combo
        }
        if occupiedSystemCombos.contains(combo) || conflictsWithOtherAction {
            inlineCollisionError = Self.shortcutCollisionCopy
            recorderState = .idle
            return false
        }

        let status: MacCarbonRegistrationStatus
        if let carbonRegistrar {
            status = carbonRegistrar(action, combo)
        } else {
            #if os(macOS)
            status = registerCarbonHotKeyInSystem(action: action, combo: combo)
            #else
            status = .success
            #endif
        }
        switch status {
        case .conflict:
            inlineCollisionError = Self.shortcutCollisionCopy
            recorderState = .idle
            return false
        case .failure:
            inlineCollisionError = Self.shortcutCollisionCopy
            recorderState = .idle
            return false
        case .success:
            bindings[action] = MacHotkeyBinding(action: action, isEnabled: true, keyCombo: combo)
            inlineCollisionError = nil
            recorderState = .idle
            return true
        }
    }

    /// Clears a shortcut back to off and unregisters its Carbon hotkey.
    public func clearShortcut(for action: MacGlobalHotkeyAction) {
        carbonUnregistrar?(action)
        #if os(macOS)
        if let ref = hotKeyRefs.removeValue(forKey: action) {
            UnregisterEventHotKey(ref)
        }
        #endif
        bindings[action] = MacHotkeyBinding(action: action, isEnabled: false, keyCombo: nil)
        inlineCollisionError = nil
    }

    /// Checks whether macOS Secure Event Input (`IsSecureEventInputEnabled()`)
    /// is currently active (e.g. a password field is focused).
    public var isSecureEventInputEnabled: Bool {
        secureInputProvider()
    }

    /// Attempts to trigger `action`.  Refuses to fire when the shortcut is
    /// disabled or when `IsSecureEventInputEnabled()` is true.
    @discardableResult
    public func triggerIfAllowed(_ action: MacGlobalHotkeyAction) -> Bool {
        guard let current = bindings[action], current.isEnabled, current.keyCombo != nil else {
            return false
        }
        guard !isSecureEventInputEnabled else {
            return false
        }
        triggeredHistory.append(action)
        return true
    }

    #if os(macOS)
    /// Performs live Carbon `RegisterEventHotKey` registration when running in
    /// the macOS app process.
    public func registerCarbonHotKeyInSystem(action: MacGlobalHotkeyAction, combo: MacKeyCombo) -> MacCarbonRegistrationStatus {
        installCarbonEventHandlerIfNeeded()
        if let existing = hotKeyRefs.removeValue(forKey: action) {
            UnregisterEventHotKey(existing)
        }
        let hotKeyID = EventHotKeyID(signature: OSType(0x42464C54), id: action.carbonHotKeyID) // 'BFLT'
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            combo.keyCode,
            combo.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == OSStatus(eventHotKeyExistsErr) {
            inlineCollisionError = Self.shortcutCollisionCopy
            return .conflict
        }
        guard status == noErr, let ref else {
            return .failure(status)
        }
        hotKeyRefs[action] = ref
        return .success
    }

    /// Installs the `kEventHotKeyPressed` handler once, so a registered
    /// shortcut actually reaches `triggerIfAllowed`.
    private func installCarbonEventHandlerIfNeeded() {
        guard carbonEventHandler == nil else { return }
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        var handlerRef: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData in
                MacGlobalHotkeyManager.handleCarbonHotKeyEvent(event: event, userData: userData)
            },
            1,
            &eventType,
            Unmanaged.passUnretained(self).toOpaque(),
            &handlerRef
        )
        if status == noErr {
            carbonEventHandler = handlerRef
        }
    }

    /// Routes a Carbon hotkey press to the manager that registered it.
    private static func handleCarbonHotKeyEvent(
        event: EventRef?,
        userData: UnsafeMutableRawPointer?
    ) -> OSStatus {
        guard let event, let userData else { return noErr }
        var hotKeyID = EventHotKeyID()
        let status = GetEventParameter(
            event,
            EventParamName(UInt32(kEventParamDirectObject)),
            EventParamType(UInt32(typeEventHotKeyID)),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            nil,
            &hotKeyID
        )
        guard status == noErr else { return status }
        let manager = Unmanaged<MacGlobalHotkeyManager>.fromOpaque(userData).takeUnretainedValue()
        if let action = MacGlobalHotkeyAction(carbonHotKeyId: hotKeyID.id) {
            _ = manager.triggerIfAllowed(action)
        }
        return noErr
    }
    #endif
}

// MARK: - 3. Native Notifications Coordinator

/// Candidate events evaluated by `MacNotificationCoordinator`.
///
/// Only the first three blocking kinds ever produce a macOS user notification;
/// routine progress, normal completions, and connection state transitions are
/// strictly filtered out.
public enum MacCandidateNotificationEvent: Equatable, Sendable {
    case botNeedsApproval(
        botId: String,
        botName: String,
        threadId: String,
        requestId: String,
        summary: String
    )
    case botAskedQuestion(
        botId: String,
        botName: String,
        threadId: String,
        requestId: String,
        question: String
    )
    case callOrMentionNeedsPerson(
        botId: String,
        botName: String,
        threadId: String,
        message: String
    )
    /// Routine tool / step progress: NEVER notifies.
    case routineProgress(botId: String, threadId: String, detail: String)
    /// Normal turn completion: NEVER notifies.
    case normalCompletion(botId: String, threadId: String, summary: String)
    /// Harness connection lost or restored: NEVER notifies.
    case connectionStateChanged(isConnected: Bool)

    public var threadId: String? {
        switch self {
        case .botNeedsApproval(_, _, let threadId, _, _),
             .botAskedQuestion(_, _, let threadId, _, _),
             .callOrMentionNeedsPerson(_, _, let threadId, _),
             .routineProgress(_, let threadId, _),
             .normalCompletion(_, let threadId, _):
            return threadId
        case .connectionStateChanged:
            return nil
        }
    }

    public var requiresPersonAttention: Bool {
        switch self {
        case .botNeedsApproval, .botAskedQuestion, .callOrMentionNeedsPerson:
            return true
        case .routineProgress, .normalCompletion, .connectionStateChanged:
            return false
        }
    }

    /// Maps a harness notify frame onto the candidate event the coordinator
    /// evaluates.
    ///
    /// The wire protocol carries five kinds.  `approval` and `question` are
    /// the two kinds where a request is waiting on a person, and `takeover`
    /// is the third:  the bot needs the person's hands (a sign-in, or a
    /// computer-control lease), so it reaches for them.  `done` and
    /// `routine-failed` are routine progress and NEVER notify.
    public init(notificationFrame: NotificationFrame) {
        switch notificationFrame.kind {
        case "approval":
            self = .botNeedsApproval(
                botId: notificationFrame.botId,
                botName: notificationFrame.botName,
                threadId: notificationFrame.threadId,
                requestId: notificationFrame.requestId ?? "",
                summary: notificationFrame.body
            )
        case "question":
            self = .botAskedQuestion(
                botId: notificationFrame.botId,
                botName: notificationFrame.botName,
                threadId: notificationFrame.threadId,
                requestId: notificationFrame.requestId ?? "",
                question: notificationFrame.body
            )
        case "takeover":
            // The harness asks for the person's hands.  It carries no
            // request id, because there is no card to answer — the person
            // just has to take over.
            self = .callOrMentionNeedsPerson(
                botId: notificationFrame.botId,
                botName: notificationFrame.botName,
                threadId: notificationFrame.threadId,
                message: notificationFrame.body
            )
        case "routine-failed":
            self = .routineProgress(
                botId: notificationFrame.botId,
                threadId: notificationFrame.threadId,
                detail: notificationFrame.body
            )
        default:
            self = .normalCompletion(
                botId: notificationFrame.botId,
                threadId: notificationFrame.threadId,
                summary: notificationFrame.body
            )
        }
    }
}

/// A stable saved host identity and the runtime used for a desktop alert.
public enum MacNotificationSource: Equatable, Sendable {
    case nativeMac
    case localHarness
    case server(recordID: UUID, pinnedHostID: String)

    fileprivate var payloadValue: String {
        switch self {
        case .nativeMac: return "native-mac"
        case .localHarness: return "local-harness"
        case .server(let id, let pinned): return "server:\(id.uuidString):\(pinned)"
        }
    }

    fileprivate init?(payloadValue: String) {
        switch payloadValue {
        case "native-mac": self = .nativeMac
        case "local-harness": self = .localHarness
        default:
            let fields = payloadValue.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3, fields[0] == "server", let id = UUID(uuidString: String(fields[1])),
                  HostRecord.validHostId(String(fields[2])) else { return nil }
            self = .server(recordID: id, pinnedHostID: String(fields[2]))
        }
    }
}

public struct MacNotificationOpenTarget: Equatable, Sendable {
    public enum Conversation: Equatable, Sendable {
        case bot(id: String, threadID: String)
        case room(id: String)
    }

    public let source: MacNotificationSource
    private let botID: String
    private let threadID: String

    public func conversation(source: MacNotificationSource, bots: [Bot], rooms: [Room]) -> Conversation? {
        guard source == self.source else { return nil }
        let botOwners = bots.filter { MacThreadList.lists(threadID, of: $0) }
        let roomOwners = rooms.filter { room in
            room.threadId == threadID || room.tasks?.contains { $0.threadId == threadID } == true
        }
        guard botOwners.count + roomOwners.count == 1 else { return nil }
        if let bot = botOwners.first, bot.id.utf8.elementsEqual(botID.utf8),
           bots.filter({ $0.id == botID }).count == 1,
           bot.threadId.utf8.elementsEqual(threadID.utf8) ||
                bot.tasks?.contains(where: { $0.threadId.utf8.elementsEqual(threadID.utf8) }) == true {
            return .bot(id: botID, threadID: threadID)
        }
        if let room = roomOwners.first, room.threadId.utf8.elementsEqual(threadID.utf8),
           rooms.filter({ $0.id == room.id }).count == 1,
           room.memberIds.contains(where: { $0.utf8.elementsEqual(botID.utf8) }) {
            return .room(id: room.id)
        }
        return nil
    }

    fileprivate init?(userInfo: [AnyHashable: Any]) {
        guard let value = userInfo["macNotificationSource"] as? String,
              let source = MacNotificationSource(payloadValue: value),
              let botID = userInfo["botId"] as? String, Self.validID(botID),
              let threadID = userInfo["threadId"] as? String, Self.validID(threadID) else { return nil }
        self.source = source
        self.botID = botID
        self.threadID = threadID
    }

    private static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.unicodeScalars.allSatisfy {
            !CharacterSet.whitespacesAndNewlines.contains($0) && !CharacterSet.controlCharacters.contains($0)
        }
    }
}

public enum MacNotificationResponse: Equatable, Sendable {
    case activate
    case open(MacNotificationOpenTarget)

    public init?(actionIdentifier: String, userInfo: [AnyHashable: Any]) {
        guard actionIdentifier == UNNotificationDefaultActionIdentifier ||
              actionIdentifier == NotificationActionIdentifier.open else { return nil }
        self = MacNotificationOpenTarget(userInfo: userInfo).map(Self.open) ?? .activate
    }
}

/// Holds one click while the launch route resolves or a verified connection is in flight.
public struct MacNotificationPendingOpen: Sendable {
    private struct Connection: Equatable, Sendable {
        let source: MacNotificationSource
        let generation: UUID
    }

    private var resolvingLaunch = true
    private var connection: Connection?
    private var pending: MacNotificationOpenTarget?
    private var expiresAt: ContinuousClock.Instant?

    public init() {}

    public mutating func receive(_ target: MacNotificationOpenTarget?, now: ContinuousClock.Instant = .now) {
        pending = nil
        expiresAt = nil
        guard let target, resolvingLaunch || connection?.source == target.source else { return }
        pending = target
        // A retry loop can last indefinitely. Drop a click that would open much later.
        if !resolvingLaunch { expiresAt = now.advanced(by: .seconds(60)) }
    }

    public mutating func begin(source: MacNotificationSource?, generation: UUID, now: ContinuousClock.Instant = .now) {
        guard let source else {
            cancel()
            return
        }
        let next = Connection(source: source, generation: generation)
        if connection == next { return }
        if resolvingLaunch, pending?.source == source {
            expiresAt = now.advanced(by: .seconds(60))
        } else {
            pending = nil
            expiresAt = nil
        }
        resolvingLaunch = false
        connection = next
    }

    public mutating func finish(
        source: MacNotificationSource?, generation: UUID, now: ContinuousClock.Instant = .now
    ) -> MacNotificationOpenTarget? {
        guard let connection, connection.generation == generation else { return nil }
        defer { cancel() }
        guard source == connection.source, let expiresAt, now < expiresAt else { return nil }
        return pending
    }

    public mutating func cancel() {
        resolvingLaunch = false
        connection = nil
        pending = nil
        expiresAt = nil
    }
}

/// Builds and submits the macOS notification for a deliverable payload.
public enum MacNotificationCenter {
    fileprivate static let openActionTitle = "Open"

    /// Keep the category identities of existing banners and offer navigation on Mac.
    static func categories() -> Set<UNNotificationCategory> {
        let open = UNNotificationAction(
            identifier: NotificationActionIdentifier.open, title: openActionTitle, options: [.foreground]
        )
        let identifiers = [
            NotificationCategoryIdentifier.approval, NotificationCategoryIdentifier.question,
            NotificationCategoryIdentifier.update
        ]
        return Set(identifiers.map { UNNotificationCategory(identifier: $0, actions: [open], intentIdentifiers: [], options: []) })
    }

    public static func registerCategories() {
        UNUserNotificationCenter.current().setNotificationCategories(categories())
    }

    public static func userInfo(for payload: MacDeliverableNotification, source: MacNotificationSource) -> [String: String] {
        ["botId": payload.botId, "threadId": payload.threadId, "macNotificationSource": source.payloadValue]
    }

    /// Hands a payload to `UNUserNotificationCenter`.
    public static func submit(_ payload: MacDeliverableNotification, source: MacNotificationSource?) {
        #if os(macOS)
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = payload.body
        content.categoryIdentifier = payload.categoryIdentifier
        content.interruptionLevel = payload.interruptionLevel.unNotificationInterruptionLevel
        content.threadIdentifier = payload.threadId
        if let source { content.userInfo = userInfo(for: payload, source: source) }
        let request = UNNotificationRequest(
            identifier: payload.identifier,
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
        #endif
    }
}

/// Built notification payload ready for `UNUserNotificationCenter`.
public struct MacDeliverableNotification: Equatable, Sendable {
    public enum InterruptionLevel: String, Equatable, Sendable {
        /// Breaks through Focus modes, the way an approval or a question
        /// does on the paired phone.
        case timeSensitive
        /// An ordinary banner, the way a takeover is delivered on the
        /// paired phone (`APNS_UPDATE_CATEGORY`, `interruptionLevel:
        /// "active"`).
        case active

        /// The `UNUserNotificationCenter` level that matches this one.
        public var unNotificationInterruptionLevel: UNNotificationInterruptionLevel {
            switch self {
            case .timeSensitive: return .timeSensitive
            case .active: return .active
            }
        }
    }

    public let identifier: String
    public let title: String
    public let body: String
    public let categoryIdentifier: String
    public let actionTitles: [String]
    public let supportsInlineTextReply: Bool
    public let interruptionLevel: InterruptionLevel
    public let threadId: String
    public let botId: String
    public let requestId: String?

    public init(
        identifier: String,
        title: String,
        body: String,
        categoryIdentifier: String,
        actionTitles: [String],
        supportsInlineTextReply: Bool,
        interruptionLevel: InterruptionLevel = .timeSensitive,
        threadId: String,
        botId: String,
        requestId: String?
    ) {
        self.identifier = identifier
        self.title = title
        self.body = body
        self.categoryIdentifier = categoryIdentifier
        self.actionTitles = actionTitles
        self.supportsInlineTextReply = supportsInlineTextReply
        self.interruptionLevel = interruptionLevel
        self.threadId = threadId
        self.botId = botId
        self.requestId = requestId
    }
}

/// Evaluation outcome for a candidate notification event.
public enum MacNotificationDecision: Equatable, Sendable {
    case deliver(MacDeliverableNotification)
    case suppressedNonBlockingEvent
    case suppressedAlreadyOnScreen
    case suppressedPermissionDenied(statusBanner: String, actionTitle: String)
}

/// Authorization states for macOS notifications.
public enum MacNotificationPermissionState: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
}

/// Coordinates macOS native notifications, enforcing the 3-kind filter,
/// active-thread suppression, lazy permission prompting, and denied-permission
/// Settings status copy.
public final class MacNotificationCoordinator: @unchecked Sendable {
    public static let notificationsOffStatusCopy = "Notifications are off.  Bots that need you will wait in the menubar"
    public static let openSettingsActionTitle = "Open Settings"

    public private(set) var permissionState: MacNotificationPermissionState
    public private(set) var hasRequestedPermission: Bool = false
    public private(set) var deliveredNotifications: [MacDeliverableNotification] = []
    public var activeOnScreenThreadId: String?
    public var isMainWindowVisibleAndFocused: Bool = true

    private let permissionGrantResult: Bool
    private let notificationSubmitter: (@Sendable (MacDeliverableNotification) -> Void)?

    public init(
        initialPermission: MacNotificationPermissionState = .notDetermined,
        permissionGrantResult: Bool = true,
        notificationSubmitter: (@Sendable (MacDeliverableNotification) -> Void)? = nil
    ) {
        // Never requests permission at launch (`hasRequestedPermission` starts false).
        self.permissionState = initialPermission
        self.permissionGrantResult = permissionGrantResult
        self.notificationSubmitter = notificationSubmitter
    }

    /// Records the system's answer to the notification permission request.
    ///
    /// The app asks the system once, lazily, at the first person-blocking
    /// event;  this is where that answer lands.
    public func applyResolvedPermission(_ granted: Bool) {
        hasRequestedPermission = true
        permissionState = granted ? .authorized : .denied
    }

    /// Status banner shown in Settings when notification permission is refused.
    public var settingsStatusBanner: String? {
        permissionState == .denied ? Self.notificationsOffStatusCopy : nil
    }

    /// Action button label shown next to `settingsStatusBanner` when denied.
    public var settingsActionTitle: String? {
        permissionState == .denied ? Self.openSettingsActionTitle : nil
    }

    /// Evaluates a candidate event and delivers it if allowed.
    ///
    /// 1. Routine progress, normal completions, and connection changes NEVER notify
    ///    and NEVER trigger a permission request.
    /// 2. If `event.threadId == activeOnScreenThreadId` while the window is active,
    ///    the notification is suppressed.
    /// 3. If permission is `.notDetermined`, requests permission now (at the first
    ///    moment a bot actually needs the person).
    /// 4. If permission is `.denied`, suppresses delivery and surfaces
    ///    `"Notifications are off.  Bots that need you will wait in the menubar"`
    ///    with action `"Open Settings"`.
    @discardableResult
    public func handleEvent(_ event: MacCandidateNotificationEvent) -> MacNotificationDecision {
        guard event.requiresPersonAttention else {
            return .suppressedNonBlockingEvent
        }

        if isMainWindowVisibleAndFocused,
           let eventThreadId = event.threadId,
           let activeThreadId = activeOnScreenThreadId,
           eventThreadId == activeThreadId {
            return .suppressedAlreadyOnScreen
        }

        if permissionState == .notDetermined {
            hasRequestedPermission = true
            permissionState = permissionGrantResult ? .authorized : .denied
        }

        guard permissionState == .authorized else {
            return .suppressedPermissionDenied(
                statusBanner: Self.notificationsOffStatusCopy,
                actionTitle: Self.openSettingsActionTitle
            )
        }

        let payload = buildDeliverableNotification(for: event)
        deliveredNotifications.append(payload)
        notificationSubmitter?(payload)
        return .deliver(payload)
    }

    private func buildDeliverableNotification(for event: MacCandidateNotificationEvent) -> MacDeliverableNotification {
        switch event {
        case .botNeedsApproval(let botId, let botName, let threadId, let requestId, let summary):
            return MacDeliverableNotification(
                identifier: "approval:\(threadId):\(requestId)",
                title: "\(botName) needs approval",
                body: summary,
                categoryIdentifier: NotificationCategoryIdentifier.approval,
                actionTitles: [MacNotificationCenter.openActionTitle],
                supportsInlineTextReply: false,
                interruptionLevel: .timeSensitive,
                threadId: threadId,
                botId: botId,
                requestId: requestId
            )
        case .botAskedQuestion(let botId, let botName, let threadId, let requestId, let question):
            return MacDeliverableNotification(
                identifier: "question:\(threadId):\(requestId)",
                title: "\(botName) asked a question",
                body: question,
                categoryIdentifier: NotificationCategoryIdentifier.question,
                actionTitles: [MacNotificationCenter.openActionTitle],
                supportsInlineTextReply: false,
                interruptionLevel: .timeSensitive,
                threadId: threadId,
                botId: botId,
                requestId: requestId
            )
        case .callOrMentionNeedsPerson(let botId, let botName, let threadId, let message):
            return MacDeliverableNotification(
                identifier: "mention:\(threadId):\(UUID().uuidString)",
                title: botName,
                body: message,
                categoryIdentifier: NotificationCategoryIdentifier.update,
                actionTitles: [MacNotificationCenter.openActionTitle],
                supportsInlineTextReply: false,
                // An ordinary banner, not a Focus-mode interruption:  the
                // paired phone delivers a takeover the same way, and a
                // takeover asks for the person's hands rather than for an
                // answer.
                interruptionLevel: .active,
                threadId: threadId,
                botId: botId,
                requestId: nil
            )
        case .routineProgress, .normalCompletion, .connectionStateChanged:
            preconditionFailure("Non-blocking events are filtered before building a notification payload.")
        }
    }
}
