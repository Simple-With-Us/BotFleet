// App entry, and the one place that decides when the event stream lives.
//
// A phone is not a desktop: the stream is torn down the moment the app
// leaves the screen's short background grace period, because iOS is going to
// suspend it anyway and doing it deliberately means the cursor is written
// down at a known point. Coming back asks the harness what was missed rather
// than asking for everything.
import SwiftUI
import CompanionCore
import UIKit
import UserNotifications

/// Let the approval use the space beneath the camera while it is showing.
/// Removing the banner from layout does not dismiss the available update.
struct ApprovalIslandPresentedKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

@main
struct CompanionApp: App {
    @UIApplicationDelegateAdaptor(CompanionAppDelegate.self) private var appDelegate
    @StateObject private var session: Session
    @StateObject private var testFlightUpdate = TestFlightUpdateMonitor()
    @Environment(\.scenePhase) private var scenePhase
    @State private var liveActivities: LiveActivityCoordinator
    @State private var approvalIslandPresented = false

    init() {
        SentryTelemetry.start()
        let session = Session()
        _session = StateObject(wrappedValue: session)
        // Answer from the island or the Lock Screen.  Installed here rather
        // than in `onAppear` because a `LiveActivityIntent` launches this
        // process in the background without ever showing the scene, so a route
        // wired on appearance would be nil at exactly the moment a Lock Screen
        // tap needs it.
        LiveActivityApprovalRoute.install(session: session)
        // A push-to-start wake can end without any scene appearing.
        let coordinator = LiveActivityCoordinator()
        _liveActivities = State(initialValue: coordinator)
        coordinator.observePushedActivities(session: session)
        appDelegate.onDeviceToken = { hex in
            Task { await session.registerPushToken(hex) }
        }
        appDelegate.onRemoteRefresh = {
            try await session.refreshFromRemoteNotification()
        }
    }

    var body: some Scene {
        WindowGroup {
            launchRoot
                // Fleet UI ruling 2026-09-19: default theme is **system**, not
                // light.  We removed the explicit `.preferredColorScheme(.light)`
                // so the iOS app follows the OS appearance setting; a Light
                // Mac still boots Light and a Dark Mac boots Dark.  The owner
                // can override per-device via the iOS Settings → Display &
                // Brightness system toggle.
                .environmentObject(session)
                .environmentObject(testFlightUpdate)
                .onPreferenceChange(ApprovalIslandPresentedKey.self) { approvalIslandPresented = $0 }
                .safeAreaInset(edge: .top) {
                    if !approvalIslandPresented {
                        TestFlightUpdateBanner(monitor: testFlightUpdate)
                    }
                }
                .onAppear {
                    session.connect()
                    session.registerForRemoteNotificationsIfAllowed()
                    liveActivities.attach(to: session)
                    liveActivities.transition(to: liveActivityPhase(scenePhase))
                    Task { await testFlightUpdate.checkIfDue() }
                    // Categories and the notification-settings lookup are
                    // XPC.  Yield once so they are not inside the same
                    // main-thread turn as the first layout.
                    Task { @MainActor in
                        await Task.yield()
                        session.activateAfterFirstFrame()
                        await session.refreshNotificationAuthorization()
                    }
                    #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("-live-activity-preview") {
                        LiveActivityCoordinator.startPreviewActivity()
                    }
                    #endif
                }
                .onOpenURL { session.receiveOpenURL($0) }
                .onChange(of: scenePhase) { _, phase in
                    liveActivities.transition(to: liveActivityPhase(phase))
                    switch phase {
                    case .active:
                        session.connect()
                        Task { await session.refreshNotificationAuthorization() }
                        Task { await testFlightUpdate.checkIfDue() }
                    case .background:
                        // A reply being read keeps going: the `audio`
                        // background mode lets it outlast auto-lock, which
                        // used to cut every long read off partway.
                        session.linger()
                    case .inactive: break
                    @unknown default: break
                    }
                }
        }
    }

    /// RootView reads onboarding preferences and builds the real route.
    /// That waits until pairing restore has published, so the first layout
    /// is not also the keychain read (BOTFLEET-W).
    @ViewBuilder
    private var launchRoot: some View {
        if session.launchRestoreSettled {
            RootView()
        } else {
            CompanionLaunchPlaceholder()
        }
    }

    private func liveActivityPhase(_ phase: ScenePhase) -> LiveActivityLifecyclePhase {
        switch phase {
        case .active: return .active
        case .inactive: return .inactive
        case .background: return .background
        @unknown default: return .inactive
        }
    }
}

/// Registers for remote notifications after the user allows alerts.  The
/// token is posted to the sidecar; this process never sends an APNs push.
final class CompanionAppDelegate: NSObject, UIApplicationDelegate {
    var onDeviceToken: ((String) -> Void)?
    var onRemoteRefresh: (@MainActor @Sendable () async throws -> Bool)?

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let hex = deviceToken.map { String(format: "%02x", $0) }.joined()
        onDeviceToken?(hex)
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        // Simulator and missing entitlements land here.  Local alerts still work.
    }

    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        // Before the refresh, not after: this wake is what reconnects the
        // stream, and the harness replays the very frame this push was built
        // from.  Noting it first is what keeps that replay from drawing a
        // second banner for a notification Apple has already delivered.
        NotificationCoordinator.shared.notePushDelivered(userInfo: userInfo)
        guard let onRemoteRefresh else {
            completionHandler(.noData)
            return
        }
        Task {
            let outcome = await BackgroundRefreshCoordinator.run(timeoutNanoseconds: 15_000_000_000) {
                try await onRemoteRefresh()
            }
            switch outcome {
            case .newData: completionHandler(.newData)
            case .noData: completionHandler(.noData)
            case .failed: completionHandler(.failed)
            }
        }
    }
}

/// Static first frame while pairing restore runs off the main thread.
/// No accessibility modifiers and no asset lookup: those are what pull
/// UIKit's settings bundle onto the main thread during launch.
struct CompanionLaunchPlaceholder: View {
    var body: some View {
        Text("BotFleet")
            .font(.title2)
            .foregroundStyle(Color.gray)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct RootView: View {
    @EnvironmentObject private var session: Session
    @AppStorage("companion.onboarding.welcomeSeen") private var hasSeenWelcome = false
    @AppStorage("companion.onboarding.notificationsSeen") private var hasSeenNotificationPrompt = false
    @AppStorage(CompanionOnboardingPreferences.pendingNotificationOnboardingKey)
    private var notificationOnboardingPending = false
    @State private var pairingRequested = false

    var body: some View {
        Group {
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-tvface-preview") {
                TVFacePreviewHarness()
            } else if ProcessInfo.processInfo.arguments.contains("-composer-regression-preview") {
                ComposerScrollRegressionPreview().padding()
            } else if ProcessInfo.processInfo.arguments.contains("-chat-text-legibility-preview") {
                ChatTextLegibilityPreviewHarness()
            } else {
                mainRoutes
            }
#else
            mainRoutes
#endif
        }
        .onChange(of: session.pairingInvite) { _, invite in
            guard invite != nil else { return }
            hasSeenWelcome = true
            pairingRequested = true
        }
        .onAppear { reconcileNotificationOnboarding() }
        .onChange(of: session.notificationAuthorizationResolved) { _, _ in
            reconcileNotificationOnboarding()
        }
        .onChange(of: session.notificationAuthorization) { _, _ in
            reconcileNotificationOnboarding()
        }
        .onChange(of: notificationOnboardingPending) { _, isPending in
            if isPending { reconcileNotificationOnboarding() }
        }
        .alert(
            "Something went wrong",
            isPresented: Binding(
                get: { session.actionError != nil },
                set: { if !$0 { session.actionError = nil } }
            ),
            presenting: session.actionError
        ) { _ in
            Button("OK", role: .cancel) { session.actionError = nil }
        } message: { message in
            Text(message)
        }
        .alert(
            "Pair With The Server?",
            isPresented: Binding(
                get: { session.serverPairingOffer != nil },
                set: { if !$0 { session.declineServerPairing() } }
            ),
            presenting: session.serverPairingOffer
        ) { offer in
            // The offer itself goes with the tap: the alert clears the
            // session's copy as it closes, before the task gets to run.
            Button("Pair With The Server") { Task { await session.pairWithOfferedServer(offer) } }
            Button("Not Now", role: .cancel) { session.declineServerPairing() }
        } message: { offer in
            Text("\(offer.connection.name) will be paired beside \(session.connection?.name ?? "this Mac").\u{00A0} This iPhone follows the server when the Mac runs server-first, and falls back to the Mac when the server does not answer.")
        }
    }

    @ViewBuilder
    private var mainRoutes: some View {
        switch route {
            case .restoring:
                CompanionLaunchPlaceholder()
            case .welcome:
                CompanionWelcomeView(
                    onConnect: startPairing,
                    onSkip: {
                        hasSeenWelcome = true
                        pairingRequested = false
                    }
                )
            case .pairing:
                PairingView {
                    hasSeenWelcome = true
                    pairingRequested = false
                }
                .onAppear {
                    hasSeenWelcome = true
                    pairingRequested = true
                }
            case .unpairedHome:
                UnpairedHomeView(onConnect: startPairing)
            case .notificationPrompt:
                NotificationOnboardingView {
                    hasSeenNotificationPrompt = true
                    notificationOnboardingPending = false
                    pairingRequested = false
                }
                .onAppear { hasSeenWelcome = true }
            case .chats:
                ChatListView()
                    .onAppear {
                        hasSeenWelcome = true
                        // This is either an existing pairing or a new pairing
                        // which needed no notification education. Do not let
                        // a later voluntary unpair reopen Pairing by itself.
                        pairingRequested = false
                        reconcileNotificationOnboarding()
                    }
            case .revoked:
                UnpairedView {
                    session.signOut()
                    startPairing()
                }
        }
    }

    private var route: CompanionOnboardingRoute {
        let pairingState: CompanionPairingState
        if session.status == .unauthorized {
            pairingState = .revoked
        } else if session.connection != nil {
            pairingState = .paired
        } else {
            pairingState = .unpaired
        }
        return CompanionOnboardingRouter.route(for: .init(
            pairingState: pairingState,
            hasSeenWelcome: hasSeenWelcome,
            pairingRequested: pairingRequested,
            hasPendingPairingInvite: session.pairingInvite != nil,
            notificationOnboardingPending: notificationOnboardingPending,
            hasSeenNotificationPrompt: hasSeenNotificationPrompt,
            notificationAuthorization: notificationAuthorizationState,
            launchRestoreSettled: session.launchRestoreSettled
        ))
    }

    private var notificationAuthorizationState: CompanionNotificationAuthorizationState {
        #if DEBUG
        // Store-preview runs are deterministic screenshot fixtures, not a
        // first pairing, and must keep landing on the requested chat surface.
        if ProcessInfo.processInfo.arguments.contains("-store-preview") { return .determined }
        #endif
        guard session.notificationAuthorizationResolved else { return .unresolved }
        return session.notificationAuthorization == .notDetermined ? .notDetermined : .determined
    }

    private func reconcileNotificationOnboarding() {
        notificationOnboardingPending = CompanionNotificationOnboardingPolicy.shouldKeepPending(
            isPending: notificationOnboardingPending,
            hasCompletedStep: hasSeenNotificationPrompt,
            authorization: notificationAuthorizationState
        )
    }

    private func startPairing() {
        hasSeenWelcome = true
        pairingRequested = true
    }
}

/// The token stopped working. Almost always because someone revoked this
/// phone on the computer — which is exactly what that button is for, so the
/// honest thing is to say so and offer to pair again.
struct UnpairedView: View {
    let onPairAgain: () -> Void

    var body: some View {
        NavigationStack {
            ContentUnavailableView {
                Label("This phone was unpaired", systemImage: "lock.slash")
            } description: {
                Text("The connection was removed on your computer. Pair again to keep using your chats here.")
            } actions: {
                Button("Pair again", action: onPairAgain)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
        }
    }
}
