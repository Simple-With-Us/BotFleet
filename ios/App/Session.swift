// The app's one long-lived object: who we are paired with, what we know,
// and the stream that keeps it current.
//
// The parsing and folding live in CompanionCore. What lives here is the
// part that cannot be unit-tested and is the actual hard problem in a phone
// client — lifecycle. A phone loses its connection constantly: it locks, it
// backgrounds, it moves between wifi and cellular. So the stream is torn
// down deliberately when the app leaves the screen, and on the way back the
// server is asked what was missed rather than being asked for everything.
import Foundation
import Combine
import OSLog
import SwiftUI
import CompanionCore
import UserNotifications
import UIKit
import AVFoundation

/// Stream lifecycle, in Console.app and the Xcode console. A companion that
/// is silently not connected looks exactly like one with nothing to say, so
/// the transitions are worth being able to read.
private let log = Logger(subsystem: "com.botfleet.companion", category: "stream")

@MainActor
final class Session: ObservableObject {
    enum Status: Equatable {
        case unpaired
        case connecting
        case live
        /// The token stopped working — revoked on the computer, most likely.
        case unauthorized
        case offline(String)
        /// A sustained run of gateway failures (502/503/530-family — see
        /// `ReconnectBackoff.gatewayEscalationThreshold`), distinct from an
        /// ordinary `.offline`: Cloudflare, not the app, is answering every
        /// attempt, which means the Mac's sidecar has nothing listening.
        /// The reconnect loop keeps retrying underneath at the raised
        /// backoff cap; this status exists so the UI stops implying a
        /// quick retry will help and offers a manual one instead (IO11).
        case macOffline
    }

    private enum SnapshotHydrationOutcome {
        case applied(changed: Bool)
        case newerState
        case pairingChanged
    }

    @Published private var hostContacts = HostContactHistory(defaults: .standard)
    @Published private(set) var state = CompanionState()
    @Published private(set) var connection: Connection? {
        didSet {
            if let oldValue, !Self.samePairingID(oldValue.id, connection?.id) {
                revokeInactiveMacArtwork()
            }
        }
    }
    @Published private(set) var status: Status = .unpaired {
        didSet {
            if status == .unauthorized, let connection, connection.supportsMacControls,
               Self.samePairingID(client?.connection.id, connection.id) {
                revokeInactiveMacArtwork()
            }
        }
    }
    /// Transient, user-facing failures from an action they just took.
    @Published var actionError: String?

    func isCancellation(_ error: Error) -> Bool {
        if Task.isCancelled || error is CancellationError { return true }
        if let api = error as? APIError, api.isCancellation { return true }
        if (error as? URLError)?.code == .cancelled { return true }
        let lower = error.localizedDescription.lowercased()
        return lower == "cancelled" || lower == "canceled"
    }

    func recordActionError(_ error: Error) {
        guard !isCancellation(error) else { return }
        actionError = error.localizedDescription
    }

    /// One exact message the next opened chat should reveal.
    @Published private(set) var focusedMessageId: String?
    @Published private(set) var notificationAuthorization: UNAuthorizationStatus = .notDetermined
    /// Distinguishes a real `.notDetermined` result from the in-memory value
    /// used while notification settings are still loading at launch.
    @Published private(set) var notificationAuthorizationResolved = false
    /// A short-lived desktop handoff waiting for PairingView to present it.
    @Published private(set) var pairingInvite: PairingInvite?
    /// A code the server opened, received while this phone is paired with a
    /// Mac. It is offered rather than put through pairing, because pairing
    /// with the server does not replace the Mac.
    @Published private(set) var serverPairingOffer: PairingInvite?
    /// The newest server code offered. Unlike the offer itself it outlives
    /// the alert's closing, so a tap on an offer a newer one replaced can be
    /// told apart, and ignored.
    private var newestServerOffer: OfferedServerPairing?
    @Published var config: ConfigStatus?
    /// Cached APNs sender health from the sidecar, surfaced as a Settings
    /// row so a closed-app wake problem is visible without opening a
    /// console.  `nil` until the first fetch resolves, OR after a fetch
    /// returns 404 (older sidecar).  See `PushSenderHealthView.notReported`.
    @Published private(set) var pushSenderHealth: PushSenderHealth?
    /// True once a refresh has resolved to 404 — i.e. the sidecar
    /// predates PR #383 and does not report the route.  Distinct from
    /// "have not fetched yet" so the row can render the right copy.
    @Published private(set) var pushSenderHealthNotReported = false
    /// Shared memory (the recall corpus) status, read-only, for the Settings
    /// row.  `nil` until the first fetch resolves; a failed fetch keeps the
    /// last answer, and a 404 (a sidecar that predates the route) is
    /// `sharedMemoryNotReported`.
    @Published private(set) var sharedMemoryStatus: SharedMemoryStatus?
    @Published private(set) var sharedMemoryNotReported = false
    @Published private(set) var localVmStatus: LocalVmStatus?
    @Published private(set) var localVmError: String?
    @Published private(set) var localVmActionMessage: String?
    @Published private(set) var isRefreshingLocalVm = false
    @Published private(set) var isControllingLocalVm = false
    @Published private(set) var remoteVmStatus: RemoteVmStatus?
    @Published private(set) var remoteVmError: String?
    @Published private(set) var remoteVmActionMessage: String?
    @Published private(set) var isRefreshingRemoteVm = false
    @Published private(set) var isControllingRemoteVm = false

    /// instanceId -> driverKind, cached from the last `instances()` fetch so
    /// the chat header can resolve a bot's current-model provider mark
    /// synchronously instead of firing a network call per render.  Never
    /// parse `instanceId` for this — it is operator-named (e.g.
    /// "claude-bypass", "agy-test") and not reliably prefixed by driver kind.
    @Published private(set) var instanceDriverKinds: [String: String] = [:]
    /// Available instances cached from the last successful fetch. Preserved across
    /// transient sheet dismissals and cancelled tasks so the profile model picker
    /// never empties spuriously.
    @Published private(set) var cachedInstances: [Instance] = []
    /// The roster behind `cachedInstances` and the `describedAt` high-water mark
    /// every fetch and push is ordered by (`InstanceRoster`).  Reset with them
    /// on pair / sign-out: another computer's stamps share nothing with this one's.
    private var instanceRoster = InstanceRoster()

    /// A notification or chat link ready for the roster to open.
    @Published private(set) var notificationChat: Chat?

    // Shared across chat screens so a settled reply keeps playing when the
    // person switches chats. Audio bytes stay on the paired computer.
    private var voiceTask: Task<Void, Never>?
    private var voiceGeneration = UUID()
    private var voicePlayer: AVAudioPlayer?
    @Published var messagePlaybackSpeed = MessagePlaybackSpeed.load() {
        didSet {
            messagePlaybackSpeed.save()
            voicePlayer?.rate = messagePlaybackSpeed.rate
        }
    }
    private var replyVoiceThreadID: String?
    private var replyVoicePause: VoicePlaybackPause?
    private var resumeHostedClip = false
    /// Completion of the hosted clip that is playing.  Held so stopVoice()
    /// can end the wait: AVAudioPlayer.stop() sends no delegate callback.
    private var voicePlayback: ClipPlayback?
    /// The next hosted clip, fetched while the current one plays.
    private var voicePrefetch: Task<Data, Error>?
    /// Bots (and voices) already told this iPhone lacks their Personal Voice
    /// this session.  Auto-play must not raise the same alert every reply.
    private var personalVoiceMissingNoted: Set<String> = []
    private var voiceAudioObservers: [NSObjectProtocol] = []
    /// A read was playing when the current audio interruption began.
    private var voiceInterrupted = false
    /// DEBUG `-store-preview -preview-voice` only: voices for a profile
    /// screenshot with no paired computer.  Nil everywhere else.
    private var previewVoiceOptions: [Voice]?
    @Published private(set) var speakingMessageId: String?
    @Published private(set) var voiceReplyPaused = false
    @Published private(set) var speakingDraftOwner: UUID?

    @Published private(set) var nativeChatTextOnly: Bool?
    @Published private(set) var supportsNativeBotProfile = false
    @Published private(set) var supportsNativeTextFileSend = false
    @Published private(set) var chatRouteGeneration = 0
    // A failed send may restore its draft across address changes on the same
    // paired host, but never across a host switch or replacement pairing.
    private(set) var chatDraftRecoveryGeneration = 0
    private(set) var supportsDirectConversationSend = false
    private var chatCapabilityRefreshTask: Task<Void, Never>?

    @Published private var dialedHostName: String?
    @Published private(set) var vmHostGeneration = 0

    var vmControllerLabel: String {
        guard let active = client?.connection else { return "No active host" }
        let kind = isUsingDirectServerRoute ? "Server" : "Paired host"
        return active.name.isEmpty ? kind : "\(kind) · \(active.name)"
    }

    var hasHarnessClient: Bool { client != nil }
    private var client: CompanionClient? {
        didSet {
            let previousPairing = oldValue?.connection.id
            let nextPairing = client?.connection.id
            let hostChanged = previousPairing != nextPairing
            if hostChanged || oldValue?.connection.baseURL != client?.connection.baseURL {
                resetChatCapabilities()
                notificationRouteGeneration &+= 1
                clearNotificationFocus()
                if searchFocusedTarget != nil { focusedMessageId = nil }
                searchFocusedTarget = nil
                if !hostChanged {
                    // Another address of this pairing resumes its own reply and cursor.
                    flushDeltas()
                    if !state.loadingThread.isEmpty { state.loadingThread.removeAll() }
                }
            }
            if hostChanged {
                if previousPairing != nil, nextPairing != nil, voiceTask != nil { stopVoice() }
                resetAvatarCache()
                vmHostGeneration &+= 1
                localVmStatus = nil
                remoteVmStatus = nil
                localVmError = nil
                remoteVmError = nil
                localVmActionMessage = nil
                remoteVmActionMessage = nil
                isRefreshingLocalVm = false
                isRefreshingRemoteVm = false
                isControllingLocalVm = false
                isControllingRemoteVm = false
                chatDraftRecoveryGeneration &+= 1
                notificationHostGeneration &+= 1
                instanceDriverKinds = [:]
                cachedInstances = []
                instanceRoster.reset()
                notificationRetry = nil
                linkedTranscriptTarget = nil
                if notificationChat != nil { notificationChat = nil }
                if let previousPairing, let nextPairing {
                    discardDeltas()
                    let stillPaired = connection?.id == previousPairing || connection?.bridgeConnection?.id == previousPairing
                    state = hostStateCache.activate(
                        pairingID: nextPairing, parking: state,
                        for: stillPaired && status != .unauthorized ? previousPairing : nil
                    )
                    focusedMessageId = nil
                    status = .connecting
                    NotificationCoordinator.shared.setBadge(state.unreadCount)
                }
            }
            let name = client?.connection.name
            if dialedHostName != name {
                dialedHostName = name
            }
            if liveActivityPairingID != nextPairing {
                liveActivityPairingID = nextPairing
            }
        }
    }
    /// The device token, kept in memory so the client can be rebuilt when the
    /// dial moves to another stored host. The keychain remains the only place
    /// it is persisted.
    private var token: String?
    /// The token of this phone's pairing with the server's bridge, when it
    /// has one. Kept beside `token`, never in its place: a route of the Mac
    /// sends `token`, a route of the server sends this one, and neither ever
    /// travels to the other.
    private var bridgeToken: String?
    /// The Mac placement probe in flight, if any.
    private var placementProbe: Task<Void, Never>?
    /// True when the server's token could not be read because the keychain
    /// was locked: read again each time the app comes to the front, until it
    /// reads.
    private var serverTokenUnread = false
    /// Which of the connection's stored hosts the next attempt dials. The
    /// walk advances on address-shaped failures and the winner is promoted —
    /// and persisted — when a stream goes live.
    private var rotation = CandidateRotation(hosts: [])
    private var streamTask: Task<Void, Never>?
    /// Streamed deltas held between publishes (BF-2608). The buffer is pure
    /// policy in CompanionCore; the clock and every flush decision live here.
    /// `bufferedSeq` is the newest sequence a held delta carried: the cursor
    /// commits when the buffer drains, not per token, because touching the
    /// `@Published` state to advance it would publish anyway and defeat the
    /// batching. A crash inside one 50 ms window replays those deltas on
    /// reconnect, which is safe — live text is not persisted, and settled
    /// messages dedupe by id.
    private var deltaBuffer = StreamingDeltaBuffer()
    private var deltaFlushTask: Task<Void, Never>?
    private var bufferedSeq: Int?
    /// Best-effort authenticated route refresh started by the latest live SSE
    /// hello. Kept separate so endpoint discovery never stalls event delivery.
    private var endpointRefreshTask: Task<Void, Never>?
    /// Polls `state.macUpdateStatus` on a short interval while a run is in
    /// progress.  The updater stops the harness partway through and restarts
    /// it — see `docs/rollouts/2026-09-12-safe-mac-updater.md` — which drops
    /// this event stream along with whatever frame would have said the run
    /// finished.  The reconnect below asks once more on its own; this is the
    /// backstop for the stretch in between, and for a phone that stays
    /// backgrounded through the whole restart and never sees a reconnect at all.
    private var macUpdatePollTask: Task<Void, Never>?
    /// How long to wait before each successive attempt, in seconds, indexed
    /// by how many have failed in a row; the last entry repeats.  A run that
    /// is answering keeps the five-second cadence, and a Mac that has gone
    /// quiet is backed off rather than hammered — the harness's own desktop
    /// hook does the same thing from the other side.
    private static let macUpdatePollBackoff = [5, 10, 30, 60]
    /// How long the poll keeps asking a Mac that has stopped answering
    /// altogether before giving up.  The restart the updater performs is
    /// seconds to a minute; ten minutes of unbroken silence is a Mac that is
    /// not coming back on its own — asleep, wedged, or rolled back without a
    /// restart — and polling it forever only burns battery behind a spinner
    /// that will never move.  Measured from the first failure of the current
    /// run of them, not from the start of the install, so a long but healthy
    /// transaction is never cut short.
    private static let macUpdateGiveUpAfterSilence: TimeInterval = 10 * 60
    /// Set when the poll above gave up with a run still outstanding, so the
    /// card can offer to ask again instead of spinning on "Installing…"
    /// forever.  Cleared by the next status to arrive from anywhere.
    @Published private(set) var macUpdateContactLost = false
    /// Identifies the task currently stored in `streamTask`. A cancelled task
    /// can finish after its replacement starts; its cleanup must not clear
    /// the replacement's handle.
    private var streamGeneration = 0
    /// Bumped on pair / restore / sign-out so an in-flight instances warm
    /// cannot write the previous computer's provider map onto a new pairing.
    private var pairingGeneration = 0 {
        didSet {
            if voiceTask != nil { stopVoice() }
            chatDraftRecoveryGeneration &+= 1
            resetChatCapabilities()
        }
    }
    private var pairingAttemptGeneration = 0
    private var hostStateCache = CompanionHostStateCache()
    private var bridgeSendGeneration = 0
    @Published private var rejectedSendDrafts: [SendDestination: [RejectedSendDraft]] = [:]
    let questionDrafts = PendingQuestionDraftStore<SendPairing>()
    private var queueCancellations: Set<QueueCancellation> = []

    private func resetChatCapabilities() {
        chatRouteGeneration &+= 1
        chatCapabilityRefreshTask?.cancel()
        chatCapabilityRefreshTask = nil
        supportsDirectConversationSend = false
        nativeChatTextOnly = nil
        supportsNativeBotProfile = false
        supportsNativeTextFileSend = false
    }
    private var reconnectBackoff = ReconnectBackoff()
    /// Open computer panels per bot.  A view can be pushed twice in a
    /// navigation stack; its last close releases that bot's subscription.
    private var screenWatchers: [String: Int] = [:]
    /// Authenticated avatar bytes shared by roster, header, group and task
    /// surfaces. Both entry count and byte cost are bounded because one valid
    /// uploaded image may be 10 MB.
    private let avatarCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.countLimit = 64
        cache.totalCostLimit = 32 * 1_024 * 1_024
        return cache
    }()
    /// Concurrent first renders share one download. The id prevents an old
    /// request finishing after sign-out from removing a newer pairing's task
    /// for the same attachment path.
    private var avatarFetches: [String: (id: UUID, task: Task<Data?, Never>)] = [:]
    private var avatarCacheGeneration = 0
    /// Viewed-thread first pages in flight, by route and thread. The store's
    /// `loadingThread` flag cannot guard this on its own: these calls run
    /// before the render that would publish the flag.
    private var threadViewFetches: Set<TranscriptTarget> = []
    /// Per-mutation success flags for one settings flush.  `status` may be a
    /// recovery GET applied for display even when a PATCH failed; callers must
    /// require their own OK flag before treating the mutation as saved.
    private struct SettingsFlushOutcome: Sendable {
        var status: ConfigStatus?
        var conversationModeOK: Bool? = nil
        var terminologyOK: Bool? = nil
        var featuresOK: Bool? = nil
        var profileOK: Bool? = nil
        var timeoutOK: Bool? = nil

        /// True when at least one mutation in this flush reported failure.
        var hasFailedMutation: Bool {
            conversationModeOK == false
                || terminologyOK == false
                || featuresOK == false
                || profileOK == false
                || timeoutOK == false
        }

        /// Merge a superseded partial with the flush that inherited requeued
        /// fields.  Confirmed successes (`true`) win so an earlier PATCH in the
        /// partial flush is not lost; a requeued field that the replacement
        /// saved upgrades `false` to `true`.
        func mergingRequeuedFollow(from replacement: SettingsFlushOutcome) -> SettingsFlushOutcome {
            func mergeFlag(_ partial: Bool?, _ replacement: Bool?) -> Bool? {
                if partial == true || replacement == true { return true }
                if partial == false || replacement == false { return false }
                return nil
            }
            return SettingsFlushOutcome(
                status: replacement.status ?? status,
                conversationModeOK: mergeFlag(conversationModeOK, replacement.conversationModeOK),
                terminologyOK: mergeFlag(terminologyOK, replacement.terminologyOK),
                featuresOK: mergeFlag(featuresOK, replacement.featuresOK),
                profileOK: mergeFlag(profileOK, replacement.profileOK),
                timeoutOK: mergeFlag(timeoutOK, replacement.timeoutOK)
            )
        }
    }

    /// One-in-flight settings PATCH chain shared by every full-config settings
    /// mutation (conversation mode, terminology, features, profile, room
    /// timeout).  Concurrent cross-type saves each return a full ConfigStatus;
    /// a shared tail keeps those assignments ordered so an older snapshot
    /// cannot finish last and regress session.config.  Field-level coalesce
    /// remains per endpoint; queued work is pairing-bound and cleared on
    /// sign-out / re-pair.  Callers get nil when their own PATCH failed even
    /// if a recovery GET refreshed config for display.
    private var settingsUpdateTail: Task<SettingsFlushOutcome?, Never>?
    private var settingsUpdateGeneration = 0
    private var pendingConversationMode: String?
    private var pendingConversationMergeThreads = false
    private var pendingConversationModeSet = false
    private var pendingTerminology: String?
    private var pendingTerminologyCustom: RoomLabels?
    private var pendingTerminologySet = false
    private var pendingFeaturesShowToolCalls: Bool?
    private var pendingFeaturesSummarizeToolCalls: Bool?
    private var pendingProfileName: String?
    private var pendingProfileEmail: String?
    private var pendingProfileHasName = false
    private var pendingProfileHasEmail = false
    private var pendingRoomTurnTimeoutMinutes: Int?
    private var pendingRoomTurnTimeout = false
    /// A saved connection exists, but its token could not be read yet. Keeps
    /// "the keychain is locked" from being mistaken for "not paired".
    private var restorePending = false
    /// False until the off-main launch restore has published a result.  The
    /// root stays on a static placeholder for that interval so Welcome is not
    /// a flash for a phone that is already paired, and so the first frame
    /// does not wait on the keychain.
    @Published private(set) var launchRestoreSettled = false
    /// `connect()` ran before a client existed.  Restore completion starts
    /// the stream.
    private var connectRequested = false
    /// Bumped on sign-out and on a new pairing so an in-flight restore cannot
    /// publish the previous computer's token afterwards.
    private var launchGeneration = 0
    /// The decision the in-flight restore last published.  `finishLaunchRestore`
    /// reads it after `launchRestoreSettled` flips, which is the moment a tap
    /// that arrived during the read has to be kept or dropped.
    private var launchRestoreDecision: CompanionLaunchRestoreDecision = .unpaired
    private var launchRestoreTask: Task<Void, Never>?
    private var voiceObserversInstalled = false
    /// A notification can cold-launch the app before protected Keychain data
    /// is available. Retain the last explicitly tapped destination until the
    /// paired client can be rebuilt after unlock.
    private var pendingNotification: ChatOpenRequest?
    private var notificationHostGeneration = 0
    @Published private var notificationRouteGeneration = 0
    private var notificationOpenGeneration = 0
    private var notificationFocusedMessageID: String?
    private var searchFocusedTarget: TranscriptTarget?
    private var notificationRetry: (request: ChatOpenRequest, context: NotificationOpenContext)?
    private var linkedTranscriptTarget: TranscriptTarget?
    private var transcriptExportRosterAuthority: TranscriptAuthority?
    private var scopedRecordingAuthority: TranscriptAuthority?
    private var invalidRecordingAuthority: TranscriptAuthority?

    private static let homeChatKey = "companion.widget.homeChat.v1"
    @Published private(set) var homeChat = WidgetChatDestination(
        saved: UserDefaults.standard.stringArray(forKey: Session.homeChatKey)
    )

    private func storeHomeChat(_ next: WidgetChatDestination?) {
        guard next != homeChat else { return }
        if let values = next?.saved {
            UserDefaults.standard.set(values, forKey: Self.homeChatKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.homeChatKey)
        }
        homeChat = next
    }

    private func forgetHomeChat(for pairingID: String) {
        if homeChat?.matches(local: pairingID, authenticatedDeviceID: nil) == true {
            storeHomeChat(nil)
        }
    }

    struct HomeChatChoice {
        fileprivate let source: TranscriptTarget
        fileprivate let destination: WidgetChatDestination
        fileprivate let previous: WidgetChatDestination?
        var selected: Bool { previous == destination }
        var replacesAnotherChat: Bool { previous != nil && !selected }
    }

    func homeChatChoice(for chat: Chat, threadID: String) -> HomeChatChoice? {
        guard case .bot(let bot) = chat,
              let source = transcriptTarget(for: chat, threadID: threadID),
              let destination = currentHomeChatDestination(source), destination.owns(bot) else { return nil }
        return HomeChatChoice(source: source, destination: destination, previous: homeChat)
    }

    func toggleHomeChat(_ choice: HomeChatChoice) {
        guard choice.previous == homeChat, currentHomeChatDestination(choice.source) == choice.destination else {
            actionError = "This chat or its computer changed.\u{00A0} Open the chat again to update the widget."
            return
        }
        storeHomeChat(choice.selected ? nil : choice.destination)
    }

    private func currentHomeChatDestination(_ source: TranscriptTarget) -> WidgetChatDestination? {
        guard case .bot(let id) = source.owner, isCurrentTranscript(source), status == .live,
              transcriptExportRosterAuthority == source.route.authority,
              let bot = state.bot(id), (state.viewingThreadId(forBotId: id) ?? bot.threadId).utf8.elementsEqual(source.threadID.utf8),
              let destination = WidgetChatDestination(
                  botID: id, threadID: source.threadID, localPairingID: source.route.authority.pairing.id
              ), destination.owns(bot) else { return nil }
        return destination
    }

    private func openWidgetChat(_ url: URL) {
        let home = WidgetChatDestination.isHomeURL(url)
        guard let destination = home ? homeChat : WidgetChatDestination.activity(url) else {
            actionError = home
                ? "To choose a chat for the Home Screen, open a bot chat, tap + and choose Use for Widget."
                : "This widget link can’t identify the original conversation."
            return
        }
        let request = ChatOpenRequest.widget(destination, home: home)
        guard let (client, context) = beginChatOpen(request) else { return }
        Task { await resolveChatOpen(request, using: client, context: context) }
    }

    private enum ChatOpenRequest {
        case widget(WidgetChatDestination, home: Bool)
        case notification(NotificationTarget, expectedMessageID: String?)
        case link(botId: String, threadId: String)
    }

    private struct NotificationOpenContext: Equatable {
        let pairing: Int
        let host: Int
        let authority: TranscriptAuthority?
        let route: Int
        let request: Int
    }

    struct SendPairing: Hashable, Sendable {
        let id: String
        let generation: Int
        let bridgeGeneration: Int?
    }

    fileprivate struct TranscriptAuthority: Hashable {
        let pairing: SendPairing
        let host: Int
    }

    fileprivate struct TranscriptRoute: Hashable {
        let authority: TranscriptAuthority
        let transport: Int
    }

    private var transcriptRoute: TranscriptRoute? {
        guard let id = client?.connection.id else { return nil }
        let pairing = SendPairing(
            id: id,
            generation: pairingGeneration,
            bridgeGeneration: connection?.bridgeConnection?.id == id ? bridgeSendGeneration : nil
        )
        return TranscriptRoute(
            authority: TranscriptAuthority(pairing: pairing, host: notificationHostGeneration),
            transport: notificationRouteGeneration
        )
    }

    private func isCurrentTranscriptRoute(_ route: TranscriptRoute) -> Bool {
        !Task.isCancelled && transcriptRoute == route
    }

    private func holdsSendPairing(_ pairing: SendPairing) -> Bool {
        guard pairing.generation == pairingGeneration else { return false }
        if let bridgeGeneration = pairing.bridgeGeneration {
            return bridgeGeneration == bridgeSendGeneration && connection?.bridgeConnection?.id == pairing.id
        }
        return connection?.id == pairing.id
    }

    var transcriptPairingID: String? { client?.connection.id }
    @Published private(set) var liveActivityPairingID: String?
    struct VerifiedLiveActivityPairing: Equatable {
        fileprivate let route: TranscriptRoute
        let alias: LiveActivityPairingAlias
    }
    @Published private(set) var liveActivityPairing: VerifiedLiveActivityPairing?

    var verifiedLiveActivityPairing: VerifiedLiveActivityPairing? {
        guard status != .unauthorized, let liveActivityPairing,
              isCurrentTranscriptRoute(liveActivityPairing.route) else { return nil }
        return liveActivityPairing
    }

    private var notificationOpenContext: NotificationOpenContext {
        NotificationOpenContext(
            pairing: pairingGeneration, host: notificationHostGeneration,
            authority: transcriptRoute?.authority, route: chatRouteGeneration,
            request: notificationOpenGeneration
        )
    }

    private func isSameNotificationOpen(_ context: NotificationOpenContext) -> Bool {
        context.pairing == pairingGeneration && context.host == notificationHostGeneration
            && context.authority == transcriptRoute?.authority
            && context.request == notificationOpenGeneration
    }

    static let connectionKey = CompanionConnectionStore.connectionKey
    private static let postedPushTokenKey = "companion.pushToken.postedByPairing"
    private static let legacyPostedPushTokenKey = "companion.pushToken.posted"
    private var devicePushToken: String?
    private let pushToStartRegistration = PushToStartRegistration()
    private var pushRegistrationRunning = false
    private var pushRegistrationRequested = false
    @Published private var macApprovalLinkResult: MacApprovalLinkResult?
    @Published private var macApprovalLinkOperation: MacApprovalLinkOperation?
    private var macApprovalLinkTokenReceipt: (scope: MacApprovalLinkScope, tokens: MacApprovalLinkTokens)?
    private var macApprovalLinkTokenRefresh: MacApprovalLinkScope?

    // MARK: - Pairing

    init() {
        _ = NotificationCoordinator.shared
        NotificationCoordinator.shared.responseHandler = { [weak self] target in
            Task { @MainActor in await self?.openNotification(target) }
        }
        NotificationCoordinator.shared.approvalActionHandler = { [weak self] target, approve in
            _ = await self?.answerPendingRequest(target: target, approve: approve)
        }
        // Text input keeps the existing free-text question route.
        NotificationCoordinator.shared.replyActionHandler = { [weak self] target, message in
            _ = await self?.replyToPendingRequest(target: target, message: message)
        }
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-store-preview"),
           let url = Bundle.main.url(forResource: "StorePreview", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           var fleet = try? JSONDecoder().decode(Fleet.self, from: data) {
            connection = Connection(name: "Preview Mac", host: "preview.tailnet.ts.net", port: 8810)
            if ProcessInfo.processInfo.arguments.contains("-preview-voice") {
                seedVoicePreview(&fleet)
            }
            if ProcessInfo.processInfo.arguments.contains("-preview-off") {
                seedOffPreview(&fleet)
            }
            if ProcessInfo.processInfo.arguments.contains("-preview-server") {
                // A phone paired with the server beside the Mac, under
                // server-first, so Connection & Security has its Server
                // section to show the screenshot harness.
                var mac = Connection(name: "Preview Mac", host: "preview.tailnet.ts.net", port: 8810)
                mac.placement = .serverFirst
                if let route = CompanionEndpoint(url: "https://server.example.com", kind: .hosted, priority: 0) {
                    mac.bridgeConnection = Connection(
                        name: "BotFleet Server", host: route.host, port: route.port,
                        activeEndpoint: route, endpoints: [route],
                        allowedRouteKinds: [.hosted], allowedLocalRouteURLs: []
                    )
                }
                connection = mac
            }
            if ProcessInfo.processInfo.arguments.contains("-preview-server-offer"),
               // The offer a code from the Mac app's server card brings.
               let url = URL(string: "botfleet-ios://pair?address=https://server.example.com&code=482913&role=bridge&name=BotFleet%20Server"),
               let invite = PairingInvite.parse(url) {
                serverPairingOffer = invite
            }
            state.hydrate(fleet)
            // StorePreview bots all select instanceId "preview"; seed the
            // driver map so the chat-header provider mark appears in the
            // screenshot harness (no live client to warm from).  The fixture
            // decode stays synchronous only on this DEBUG launch, which is
            // not the production hang.
            instanceDriverKinds = ["preview": "claude"]
            status = .live
            launchRestoreSettled = true
            TranscriptScrollDemo.startIfRequested(self)
            KaraokeDemo.startIfRequested(self)
            ChatFixture.startIfRequested(self)
            return
        }
        // Screenshot and Lock Screen fixtures must paint their harness on the
        // first frame.  They have no pairing to restore, and waiting on the
        // app-group container would race the capture.
        let launchFixtures = [
            "-tvface-preview",
            "-composer-regression-preview",
            "-live-activity-preview",
        ]
        if launchFixtures.contains(where: { ProcessInfo.processInfo.arguments.contains($0) }) {
            launchRestoreSettled = true
            return
        }
#endif
        // Blob export, JSON decode, and the keychain read used to run here,
        // on the main thread, before UIKit could finish accessibility
        // startup (BOTFLEET-W).  They now run off the main thread after one
        // yield.  The notification delegate above is the part that has to
        // stay, because a cold launch can deliver an action before a frame.
        scheduleLaunchRestore(yieldsFirst: true)
    }

#if DEBUG
    /// Scroll harness only (`-scroll-demo`): change state as if the stream
    /// had delivered a frame.  `state` is otherwise written only here.
    func debugMutateState(_ body: (inout CompanionState) -> Void) {
        body(&state)
    }

    /// Karaoke fixture only (`-karaoke-demo`): show a reply as being read
    /// aloud, so its bubble wears playback controls.
    func debugSetSpeaking(_ messageId: String?) {
        replyVoiceThreadID = messageId.flatMap { id in
            state.messages.first { _, rows in rows.contains { $0.id == id } }?.key
        }
        speakingMessageId = messageId
    }

    /// `-preview-off`: Pixel is switched Off, so the chat list's dimmed row and
    /// Off label, the disabled composer and the profile's Power section can be
    /// screenshotted without a paired computer.  Pass `-open-first` as well to
    /// land on Scout, then open Pixel from the list.
    private func seedOffPreview(_ fleet: inout Fleet) {
        for index in fleet.bots.indices where fleet.bots[index].id == "preview-pixel" {
            fleet.bots[index].off = true
        }
    }

    /// `-preview-voice`: every preview bot speaks a MiniMax voice on this
    /// iPhone and a Mac Personal Voice on the Mac, with the voice engine
    /// configured, so the profile's two voice pickers can be screenshotted.
    private func seedVoicePreview(_ fleet: inout Fleet) {
        for index in fleet.bots.indices {
            fleet.bots[index].voice = "English_Graceful_Lady"
            fleet.bots[index].voices = BotVoices(mac: "personal:com.apple.speech.personalvoice.preview-mac")
            fleet.bots[index].speechDevices = ["mac", "iphone"]
        }
        // The owner's own setup: his MiniMax clone as the workspace default
        // (listed with no friendly label, so it reads as the id made
        // readable) and the seeded pronunciation list.
        config = try? JSONDecoder().decode(
            ConfigStatus.self,
            from: Data(#"""
            {"tts":{"configured":true,"voice":"jay-wedgeworth-001","provider":"minimax","pronunciations":[
              {"term":"JSON","say":"Jason"},{"term":"SaaS","say":"sass"},{"term":"SQL","say":"sequel"},
              {"term":"REGEX","say":"redge ex"},{"term":"GUI","say":"gooey"},{"term":"CAPTCHA","say":"cap cha"},
              {"term":"sudo","say":"soo doo"},{"term":"cron","say":"kron"},{"term":"OAuth","say":"oh auth"}]}}
            """#.utf8)
        )
        previewVoiceOptions = [
            Voice(id: "jay-wedgeworth-001", label: "jay-wedgeworth-001", description: "Custom"),
            Voice(id: "English_Graceful_Lady", label: "Graceful Lady"),
            Voice(id: "English_Persuasive_Man", label: "Persuasive Man"),
            Voice(id: "English_Wise_Woman", label: "Wise Woman"),
        ]
    }
#endif

    /// Drop coalesced settings PATCHes when the paired computer changes so a
    /// queued mode, terminology, name, email, toggle, or timeout cannot land
    /// on the next pairing.  Also detach `settingsUpdateTail` so the next
    /// pairing does not await an in-flight request that still targets the
    /// previous computer (and its request timeout).
    private func cancelPendingSettingsMutations() {
        pendingConversationMode = nil
        pendingConversationMergeThreads = false
        pendingConversationModeSet = false
        pendingTerminology = nil
        pendingTerminologyCustom = nil
        pendingTerminologySet = false
        pendingFeaturesShowToolCalls = nil
        pendingFeaturesSummarizeToolCalls = nil
        pendingProfileName = nil
        pendingProfileEmail = nil
        pendingProfileHasName = false
        pendingProfileHasEmail = false
        pendingRoomTurnTimeoutMinutes = nil
        pendingRoomTurnTimeout = false
        settingsUpdateGeneration += 1
        // Detach before cancel so a concurrent enqueue cannot re-chain onto
        // this task after we bump the generation.
        let abandoned = settingsUpdateTail
        settingsUpdateTail = nil
        abandoned?.cancel()
    }

    /// Categories, voice observers, and the notification-settings lookup.
    /// Idempotent.  Foreground launch calls this after the first frame.
    /// Background launch calls it from restore completion, because that
    /// process never shows a scene.
    func activateAfterFirstFrame() {
        NotificationCoordinator.shared.registerCategories()
        observeVoiceAudioSession()
    }

    /// Rebuild the last connection without blocking the main thread.
    ///
    /// Three outcomes, and keeping them apart is the whole point.  No saved
    /// connection: stay unpaired.  A saved connection whose token reads back:
    /// connect.  A saved connection whose token cannot be read *yet* — the
    /// locked keychain before a phone's first unlock after reboot, which is
    /// when iOS is most likely to have launched us in the background — hold
    /// on to it and try again.  Only the middle case is a real pairing, and
    /// only the first should ever send someone back to the pairing screen.
    ///
    /// `yieldsFirst` is the cold-launch path.  One turn of the main executor
    /// lets UIKit drain the accessibility startup block before this task
    /// does file or keychain work.
    private func scheduleLaunchRestore(yieldsFirst: Bool) {
        guard launchRestoreTask == nil else { return }
        let generation = launchGeneration
        launchRestoreTask = Task { [weak self] in
            if yieldsFirst { await Task.yield() }
            await self?.performLaunchRestore(generation: generation)
            await self?.finishLaunchRestore(generation: generation)
        }
    }

    private func performLaunchRestore(generation: Int) async {
        let saved = await Task.detached(priority: .userInitiated) { () -> CompanionLaunchSavedConnection? in
            assert(!Thread.isMainThread)
            return CompanionLaunchRestore.loadDecoded()
        }.value
        guard generation == launchGeneration else { return }
        let tokenRead: CompanionLaunchTokenRead
        var serverTokenRead: CompanionLaunchTokenRead = .missing
        if let saved {
            let connectionId = saved.connection.id
            let serverId = saved.connection.bridgeConnection?.id
            let reads = await Task.detached(priority: .userInitiated) { () -> (CompanionLaunchTokenRead, CompanionLaunchTokenRead) in
                assert(!Thread.isMainThread)
                return (Self.readLaunchToken(connectionId), serverId.map { Self.readLaunchToken($0) } ?? .missing)
            }.value
            tokenRead = reads.0
            serverTokenRead = reads.1
        } else {
            tokenRead = .missing
        }
        guard generation == launchGeneration else { return }
        if let saved {
            hostContacts = hostContacts.retaining(
                Set([saved.connection.id, saved.connection.bridgeConnection?.id].compactMap { $0 })
            )
            // Same-container dual-compat: a standard-only blob is promoted
            // into the app-group suite so a later sibling install can import
            // it.  The copy stays on this actor, after the generation check.
            CompanionConnectionStore.promoteStandardToSharedIfNeeded(
                source: saved.source,
                data: saved.data
            )
        }
        applyLaunchDecision(
            CompanionLaunchRestore.decide(saved: saved?.connection, token: tokenRead),
            serverToken: serverTokenRead
        )
    }

    private nonisolated static func readLaunchToken(_ connectionId: String) -> CompanionLaunchTokenRead {
        do {
            if let token = try Keychain.token(for: connectionId) {
                return .token(token)
            }
            return .missing
        } catch let error as KeychainError {
            return .unavailable(isLocked: error.isLocked, message: error.localizedDescription)
        } catch {
            return .unavailable(isLocked: false, message: error.localizedDescription)
        }
    }

    private func applyLaunchDecision(
        _ decision: CompanionLaunchRestoreDecision,
        serverToken: CompanionLaunchTokenRead = .missing
    ) {
        launchRestoreDecision = decision
        switch decision {
        case .unpaired:
            revokeInactiveMacArtwork()
            restorePending = false
            storeHomeChat(nil)
            hostContacts = hostContacts.retaining([])
        case .waitForKeychain(let saved, let message):
            // Keep the connection and say why.  `.offline` rather than
            // `.unpaired` matters: the latter is what puts PairingView on
            // screen, and asking for a new code is the one recovery that
            // costs a walk to the computer.
            connection = saved
            restorePending = true
            status = .offline(message)
        case .connect(let saved, let stored):
            connection = saved
            if saved.supportsMacControls, saved.bridgeConnection?.isServerPairing == true {
                LiveActivityAvatarCache.pushedMacFiles?.keepOnly(savedPairingID: saved.id)
            } else {
                revokeInactiveMacArtwork()
            }
            token = stored
            switch serverToken {
            case let .token(server):
                bridgeToken = server
            case .missing:
                // A server pairing whose token is gone from the keychain
                // cannot be dialed, so it is not kept: the Mac's pairing is
                // what restores.
                bridgeToken = nil
                if saved.bridgeConnection != nil { dropServerPairing() }
            case .unavailable:
                // The keychain was locked for that read. The pairing stays,
                // and the token is read again when the app next comes to the
                // front.
                bridgeToken = nil
                serverTokenUnread = saved.bridgeConnection != nil
            }
            // New connections honor the desktop's transport policy.  Automatic
            // walking is credential-safe: protected routes stay protected, while
            // a legacy/local route is only tried when it was the exact saved route.
            // The server's routes lead it when the Mac runs server-first.
            adoptWalk()
            if client == nil, let connection { client = CompanionClient(connection: connection, token: stored) }
            pairingGeneration += 1
            rejectedSendDrafts.removeAll()
            questionDrafts.removeAll()
            cancelPendingSettingsMutations()
            cachedInstances = []
            instanceRoster.reset()
            restorePending = false
            status = .connecting
        }
        // Unpaired drops a destination queued while this read was still
        // running.  Connect and a locked keychain keep it.  `finishLaunchRestore`
        // clears again, because a tap can still arrive before settle.
        if !CompanionLaunchRestore.retainsQueuedNotification(decision) {
            pendingNotification = nil
        }
    }

    private func finishLaunchRestore(generation: Int) {
        guard generation == launchGeneration else { return }
        launchRestoreTask = nil
        launchRestoreSettled = true
        // A tap can land after `applyLaunchDecision` and before this settle,
        // while `launchRestoreSettled` is still false and `openNotification`
        // is still willing to queue.  Clear that queue once the outcome is
        // unpaired, with no await in between, so the next `pair()` does not
        // open the stale chat.
        if !CompanionLaunchRestore.retainsQueuedNotification(launchRestoreDecision) {
            pendingNotification = nil
        }
        activateAfterFirstFrame()
        guard connectRequested, client != nil else { return }
        connect()
    }

    /// Drop an in-flight restore so it cannot publish over sign-out or a
    /// pairing that just committed.
    private func cancelLaunchRestore() {
        launchGeneration += 1
        pendingNotification = nil
        launchRestoreTask?.cancel()
        launchRestoreTask = nil
        launchRestoreSettled = true
    }

    private struct PairingOrigin: Equatable {
        let id: String?
        let generation: Int
    }

    private struct OfferedServerPairing: Equatable {
        let invite: PairingInvite
        let origin: PairingOrigin
    }

    private var pairingOrigin: PairingOrigin {
        PairingOrigin(id: connection?.id, generation: pairingGeneration)
    }

    private enum PairingTarget {
        case primary
        case offeredServer(OfferedServerPairing)
        case directServer
    }

    /// Redeem a one-time pairing credential. On success the device token goes
    /// to the keychain and the connection to defaults — deliberately apart,
    /// so the thing that gets backed up is never the credential.
    func pair(
        with connection: Connection,
        credential: String,
        deviceName: String,
        pairRequestId: String
    ) async throws {
        try await redeemPairing(
            with: connection,
            credential: credential,
            deviceName: deviceName,
            pairRequestId: pairRequestId,
            target: .primary
        )
    }

    /// Pairs directly with a BotFleet server alongside an existing Mac pairing
    /// without needing to trigger an offer from the Mac, and switches iOS to
    /// prefer the direct server connection immediately.
    func pairServerDirectly(
        with serverConnection: Connection,
        credential: String,
        deviceName: String,
        pairRequestId: String
    ) async throws {
        try await redeemPairing(
            with: serverConnection,
            credential: credential,
            deviceName: deviceName,
            pairRequestId: pairRequestId,
            target: .directServer
        )
    }

    private func redeemPairing(
        with connection: Connection,
        credential: String,
        deviceName: String,
        pairRequestId: String,
        target: PairingTarget
    ) async throws {
        try Task.checkCancellation()
        let origin = pairingOrigin
        switch target {
        case let .offeredServer(offer):
            guard self.connection?.allowsAdditionalServerPairing == true,
                  offer.origin == origin, offer == newestServerOffer else {
                throw CancellationError()
            }
        case .directServer:
            guard self.connection?.allowsAdditionalServerPairing == true else { throw CancellationError() }
            serverPairingOffer = nil
            newestServerOffer = nil
        case .primary:
            serverPairingOffer = nil
            newestServerOffer = nil
        }
        cancelLaunchRestore()
        pairingAttemptGeneration &+= 1
        let attempt = pairingAttemptGeneration
        func isCurrentAttempt() -> Bool {
            guard !Task.isCancelled && attempt == pairingAttemptGeneration && origin == pairingOrigin else {
                return false
            }
            if case let .offeredServer(offer) = target {
                return offer == newestServerOffer
            }
            return true
        }
        var invited = connection
        // QR invites already carry this policy. Manual entry reaches the
        // session as a parsed Connection, so establish the same consent
        // boundary here before any health probe or credential redemption.
        if invited.allowedRouteKinds == nil {
            invited.establishRoutePolicyFromInvite()
        }
        let outcome: PairingOutcome
        do {
            outcome = try await CompanionClient.pairFirstReachable(
                connection: invited,
                credential: credential,
                deviceName: deviceName,
                pairRequestId: pairRequestId
            )
        } catch {
            guard isCurrentAttempt() else { throw CancellationError() }
            throw error
        }
        // The remaining preparation and commit are synchronous on the main actor.
        guard isCurrentAttempt() else { throw CancellationError() }
        let paired = outcome.response
        // prefer the name the computer calls itself over the Bonjour label
        var stored = outcome.connection
        if !paired.serverName.isEmpty { stored.name = paired.serverName }
        // The computer knows every address it answers on, but redemption may
        // not widen the explicit route consent carried by the invite.
        stored.applyPairingAdvertisement(hosts: paired.hosts, endpoints: paired.endpoints)
        let winner = outcome.connection.activeEndpoint ?? CompanionEndpoint.direct(
            host: outcome.connection.host,
            port: outcome.connection.port,
            priority: 10_000
        )
        if let winner { stored.promote(winner) }
        if stored.endpoints?.isEmpty != false {
            stored.hosts = Array(stored.orderedHosts.prefix(8))
        }

        // A code the server opened, or a direct server pairing initiated from
        // Settings, pairs this phone with the server beside the Mac it is
        // already paired with. The Mac's pairing stays.
        switch target {
        case .offeredServer:
            guard paired.isBridge else { throw APIError.transport("Use the server’s phone pairing address.") }
            stored.bridge = nil
            try adoptServerPairing(stored, token: paired.token, preferDirectServer: nil)
            return
        case .directServer:
            guard paired.isBridge else { throw APIError.transport("Use the server’s phone pairing address.") }
            stored.bridge = nil
            try adoptServerPairing(stored, token: paired.token, preferDirectServer: true)
            return
        case .primary:
            break
        }

        try Keychain.save(paired.token, for: stored.id)
        storeHomeChat(nil)
        hostContacts = hostContacts.retaining([])
        // Write the first-pair education marker before making the connection
        // restorable. If the process stops between these writes, an orphan
        // marker is harmless while unpaired; the reverse order could restore
        // a pairing which permanently skipped this step.
        // RootView may not have received iOS's notification status yet, and
        // the app may be relaunched before that asynchronous lookup finishes.
        CompanionPairingCommitSequence.persist {
            UserDefaults.standard.set(
                true,
                forKey: CompanionOnboardingPreferences.pendingNotificationOnboardingKey
            )
        } saveConnection: {
            CompanionConnectionStore.saveConnectionData(
                try? JSONEncoder().encode(stored)
            )
        }

        pairingInvite = CompanionPairingInvitePolicy.nextInvite(
            current: pairingInvite,
            after: .pairingSucceeded
        )
        self.connection = stored
        self.token = paired.token
        let liveRoutes = winner.map { route in
            [route] + stored.orderedEndpoints.filter { $0.url != route.url }
        } ?? stored.orderedEndpoints
        self.rotation = CandidateRotation(endpoints: liveRoutes)
        self.client = CompanionClient(
            connection: winner.flatMap(stored.dialingOwnRoute) ?? stored,
            token: paired.token
        )
        pairingGeneration += 1
        hostStateCache = CompanionHostStateCache()
        rejectedSendDrafts.removeAll()
        questionDrafts.removeAll()
        cancelPendingSettingsMutations()
        self.state = CompanionState()
        instanceDriverKinds = [:]
        cachedInstances = []
        instanceRoster.reset()
        // A fresh pairing settles any restore that was still waiting on the
        // keychain — the token is in hand, so there is nothing left to retry.
        restorePending = false
        connect()
    }

    func receiveOpenURL(_ url: URL) {
        if WidgetChatDestination.isWidgetURL(url) {
            openWidgetChat(url)
            return
        }
        if ChatDeepLink.isActivityApproval(url) {
            guard let approval = ChatDeepLink.parseActivityApproval(url) else {
                actionError = "This Live Activity can’t identify the pairing and request to open."
                return
            }
            Task { await openNotification(approval.target, expectedMessageID: approval.messageID) }
            return
        }
        if let link = ChatDeepLink.parse(url) {
            openChat(botId: link.botId, threadId: link.threadId)
            return
        }
        receivePairingURL(url)
    }

    func receivePairingURL(_ url: URL) {
        let invite = PairingInvite.parse(url)
        // Anything but the server's code still replaces the pairing, so a
        // phone that is paired refuses it as ever.
        if invite?.role != .bridge {
            guard CompanionPairingInvitePolicy.allowsIncomingInvite(
                hasConnection: connection != nil,
                pairingStateIsUnpaired: status == .unpaired
            ) else {
                actionError = "This phone is already paired. Unpair it in Settings before connecting it to another computer."
                return
            }
        }
        guard let invite else {
            actionError = "That pairing invitation is not valid. Start pairing again on your computer."
            return
        }
        // The server's code pairs the phone with the server beside the Mac
        // it has, so it is offered rather than refused. Unpaired, or with a
        // pairing the Mac has revoked, it is simply the first pairing.
        if invite.role == .bridge, connection != nil, status != .unauthorized {
            guard connection?.allowsAdditionalServerPairing == true else {
                actionError = "This iPhone is already paired directly with a server.\u{00A0} Remove that connection in Settings to pair with another host."
                return
            }
            serverPairingOffer = invite
            newestServerOffer = OfferedServerPairing(invite: invite, origin: pairingOrigin)
            return
        }
        pairingInvite = CompanionPairingInvitePolicy.nextInvite(
            current: pairingInvite,
            after: .received(invite)
        )
    }

    func consumePairingInvite() {
        pairingInvite = CompanionPairingInvitePolicy.nextInvite(
            current: pairingInvite,
            after: .consumed
        )
    }

    func signOut() {
        pairingAttemptGeneration &+= 1
        cancelLaunchRestore()
        connectRequested = false
        stopVoice()
        discardDeltas()
        streamTask?.cancel()
        streamTask = nil
        endpointRefreshTask?.cancel()
        endpointRefreshTask = nil
        macUpdatePollTask?.cancel()
        macUpdatePollTask = nil
        macUpdateContactLost = false
        restorePending = false
        pendingNotification = nil
        pairingInvite = CompanionPairingInvitePolicy.nextInvite(
            current: pairingInvite,
            after: .signedOut
        )
        if let id = connection?.id { Keychain.remove(id) }
        if let server = connection?.bridgeConnection { Keychain.remove(server.id) }
        bridgeToken = nil
        serverTokenUnread = false
        serverPairingOffer = nil
        newestServerOffer = nil
        placementProbe?.cancel()
        placementProbe = nil
        CompanionConnectionStore.saveConnectionData(nil)
        storeHomeChat(nil)
        hostContacts = hostContacts.retaining([])
        UserDefaults.standard.removeObject(
            forKey: CompanionOnboardingPreferences.pendingNotificationOnboardingKey
        )
        // The sidecar forgets this device's token when the pairing is
        // removed, so a later re-pair to the very same Mac must be free to
        // post again even if the token itself never changed.
        UserDefaults.standard.removeObject(forKey: Self.postedPushTokenKey)
        UserDefaults.standard.removeObject(forKey: Self.legacyPostedPushTokenKey)
        connection = nil
        client = nil
        token = nil
        rotation = CandidateRotation(hosts: [])
        state = CompanionState()
        pushSenderHealth = nil
        pushSenderHealthNotReported = false
        sharedMemoryStatus = nil
        sharedMemoryNotReported = false
        instanceDriverKinds = [:]
        cachedInstances = []
        instanceRoster.reset()
        pairingGeneration += 1
        hostStateCache = CompanionHostStateCache()
        rejectedSendDrafts.removeAll()
        questionDrafts.removeAll()
        cancelPendingSettingsMutations()
        resetAvatarCache()
        NotificationCoordinator.shared.setBadge(0)
        status = .unpaired
    }

    // MARK: - Lifecycle

    /// Called when the app comes to the front, and once at launch.
    func connect() {
        connectRequested = true
        // A restore that found the keychain locked left `client` nil on
        // purpose. Coming to the front is the moment worth retrying on: the
        // app is on screen, so the phone is in someone's hand and unlocked.
        // The retry reads the keychain off the main thread, same as launch.
        if client == nil, !launchRestoreSettled || restorePending {
            scheduleLaunchRestore(yieldsFirst: false)
            endLinger()
            return
        }
        if client != nil, let pendingNotification {
            self.pendingNotification = nil
            let context = notificationOpenContext
            Task { [weak self] in
                guard let self, self.isSameNotificationOpen(context) else { return }
                guard let (client, openContext) = self.beginChatOpen(pendingNotification) else { return }
                await self.resolveChatOpen(pendingNotification, using: client, context: openContext)
            }
        }
        // back before the grace period ran out: keep the stream, drop the task
        endLinger()
        readTheServersTokenAgain()
        guard client != nil else { return }
        if let existing = streamTask {
            if case .offline = status {
                // Same stale-cursor hazard as `restartStream()`: publish
                // held deltas before the replacement stream resumes.
                flushDeltas()
                existing.cancel()
                streamTask = nil
            } else {
                return
            }
        }
        reconnectBackoff.reset()
        streamGeneration += 1
        let generation = streamGeneration
        streamTask = Task { [weak self] in
            guard let self else { return }
            await self.run()
            guard self.streamGeneration == generation else { return }
            self.streamTask = nil
        }
    }

    /// Pull-to-refresh: reopen the stream, and hold the control open until
    /// the connection has actually settled one way or the other.
    ///
    /// `connect()` returns the moment the task is spawned, so a `refreshable`
    /// that only calls it snaps the spinner shut before a single byte has
    /// arrived — the gesture reads as "nothing happened", on precisely the
    /// occasion it exists for. Waiting for `status` to leave `.connecting`
    /// makes the spinner mean what it appears to mean; the deadline is there
    /// so a network that never answers still gives the control back.
    func refresh() async {
        restartStream()
        connect()
        let deadline = Date().addingTimeInterval(10)
        while status == .connecting, !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(nanoseconds: 120_000_000)
        }
    }

    /// Ask the harness to include this bot's computer in the stream, for as
    /// long as something is showing it.
    ///
    /// This costs a reconnect, which is the right trade: the alternative is
    /// a base64 desktop capture arriving every few seconds for the whole
    /// session, including on cellular, whether or not anyone is looking.
    /// The reconnect resumes from the cursor, so nothing is missed.
    func watchScreen(of botId: String) {
        let count = screenWatchers[botId, default: 0]
        screenWatchers[botId] = count + 1
        if count == 0 { restartStream() }
    }

    func stopWatchingScreen(of botId: String) {
        guard let count = screenWatchers[botId] else { return }
        if count > 1 {
            screenWatchers[botId] = count - 1
        } else {
            screenWatchers.removeValue(forKey: botId)
            state.clearScreen(botId)
            restartStream()
        }
    }

    /// Reopen the stream so its query string matches what we now want. The
    /// cursor survives, so this is a gap, not a reset.
    private func restartStream() {
        guard streamTask != nil else { return }
        // Publish held deltas and commit their cursor first: the new stream
        // resumes from that cursor, so anything left buffered would be both
        // replayed by the server and flushed locally — the same tokens
        // appended twice, with no dedupe on live text (BF-2608).
        flushDeltas()
        streamTask?.cancel()
        streamTask = nil
        connect()
    }

    /// Called when the app leaves the screen. iOS will kill the connection
    /// anyway; dropping it deliberately means the cursor is written down at
    /// a known point instead of wherever the socket happened to die.
    ///
    /// A reply being read aloud is left alone: its clips come over their own
    /// requests, not this stream, and the `audio` background mode keeps it
    /// playing after the linger window closes.  Sign-out still stops it.
    func disconnect() {
        // Held deltas publish before the stream goes away, so backgrounding
        // never strands the tail of a reply mid-window (BF-2608).
        flushDeltas()
        streamTask?.cancel()
        streamTask = nil
        endpointRefreshTask?.cancel()
        endpointRefreshTask = nil
        macUpdatePollTask?.cancel()
        macUpdatePollTask = nil
        macUpdateContactLost = false
        endLinger()
    }

    private var lingerTask: UIBackgroundTaskIdentifier = .invalid
    private var lingerSleep: Task<Void, Never>?

    /// Leaving the screen: keep the stream alive for the grace period iOS
    /// allows (~30 s) rather than cutting it at once, so an approval that
    /// lands right after you swipe home still reaches the notification
    /// banner and updates the badge.  The Live Activity lifecycle ends every
    /// activity the moment the app backgrounds, so this linger buys it
    /// nothing there — only the banner and badge benefit.  After that, iOS
    /// suspends us anyway; disconnect cleanly so the cursor is written down
    /// at a known point.
    func linger() {
        guard streamTask != nil, lingerTask == .invalid else { disconnect(); return }
        // A previous request can leave a sleeper behind when iOS refuses the
        // background assertion. Never let it outlive the assertion it belongs
        // to or disconnect a later linger window.
        lingerSleep?.cancel()
        lingerSleep = nil
        let task = UIApplication.shared.beginBackgroundTask(withName: "companion.linger") { [weak self] in
            // time is up before our own timer — the system wants us gone now
            self?.disconnect()
        }
        guard task != .invalid else { disconnect(); return }
        lingerTask = task
        lingerSleep = Task { [weak self] in
            try? await Task.sleep(for: .seconds(25))
            guard !Task.isCancelled, let self, self.lingerTask != .invalid else { return }
            self.disconnect()
        }
    }

    private func endLinger() {
        lingerSleep?.cancel()
        lingerSleep = nil
        guard lingerTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(lingerTask)
        lingerTask = .invalid
    }

    /// Publish every held delta as one state mutation, and commit the
    /// cursor those deltas arrived with. Called on the flush interval, on
    /// the buffer's own bounds, before any frame that must observe or clear
    /// the live text, and when the stream ends — so the text a turn-ending
    /// frame clears, and the text a settled message supersedes, is always
    /// the complete text.
    private func flushDeltas() {
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        guard !deltaBuffer.isEmpty else {
            if let bufferedSeq { state.advance(to: bufferedSeq) }
            bufferedSeq = nil
            return
        }
        let events = deltaBuffer.drain()
        let seq = bufferedSeq
        bufferedSeq = nil
        // One assignment, one publish: mutating the `@Published` struct per
        // coalesced event plus once for the cursor would re-invalidate the
        // transcript once per stream key and defeat the batching.
        var next = state
        next.applyCoalesced(events)
        if let seq { next.advance(to: seq) }
        state = next
        NotificationCoordinator.shared.setBadge(state.unreadCount)
    }

    /// Hold deltas until the flush interval, unless the bounds trip first.
    /// The first delta of a burst arms the timer; later ones join the same
    /// window, so a steady stream publishes at the interval and a burst
    /// publishes once.
    private func scheduleDeltaFlush() {
        guard deltaFlushTask == nil else { return }
        deltaFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int64(StreamingDeltaBuffer.flushInterval * 1_000)))
            guard !Task.isCancelled, let self else { return }
            self.deltaFlushTask = nil
            self.flushDeltas()
        }
    }

    /// Drop held deltas without publishing. Sign-out replaces the whole
    /// state, so draining into it first would only publish text nobody
    /// keeps; a cancelled stream, by contrast, flushes (see `run()`),
    /// because the state survives it.
    private func discardDeltas() {
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        _ = deltaBuffer.drain()
        bufferedSeq = nil
    }

    private func run() async {
        streamAttempts: while !Task.isCancelled {
            guard let client, let route = transcriptRoute else { return }
            status = .connecting
            log.info("opening stream, cursor=\(self.state.cursor ?? "none", privacy: .public)")
            var isGatewayFailure = false
            var offlineMessage: String?
            do {
                // This connection has a fixed route and query. A deliberate
                // reconnect leaves the old attempt before it can fold a
                // frame or report a lost connection for the new route.
                for try await frame in try client.events(
                    since: state.cursor,
                    screens: !screenWatchers.isEmpty,
                    screenBotIds: Array(screenWatchers.keys).sorted()
                ) {
                    guard isCurrentTranscriptRoute(route) else { continue streamAttempts }
                    if case .hello = frame.frame {
                        recordHostContact(for: route.authority.pairing)
                    } else if status == .live {
                        recordHostContact(for: route.authority.pairing, minimumInterval: 30)
                    }
                    reconnectBackoff.reset()

                    // BF-2608: hold streamed deltas for one publish window.
                    // Anything else first publishes what is held, so a
                    // settled message, a turn ending or a reconnect never
                    // observes a live bubble missing its buffered tail.
                    if case let .runtime(event) = frame.frame {
                        switch deltaBuffer.enqueue(event) {
                        case .buffered:
                            if let seq = frame.seq { bufferedSeq = max(bufferedSeq ?? seq, seq) }
                            if deltaBuffer.shouldFlush { flushDeltas() } else { scheduleDeltaFlush() }
                            continue
                        case .dropped:
                            // Never commit past text still held: fold the
                            // sequence into the pending commit so the flush
                            // advances once, to the newest sequence seen.
                            if deltaBuffer.isEmpty {
                                if let seq = frame.seq { state.advance(to: seq) }
                            } else if let seq = frame.seq {
                                bufferedSeq = max(bufferedSeq ?? seq, seq)
                            }
                            continue
                        case .applyNow:
                            flushDeltas()
                        }
                    } else if !deltaBuffer.isEmpty {
                        flushDeltas()
                    }

                    if case let .hello(cursor, resumed) = frame.frame {
                        log.info("stream live, resumed=\(resumed, privacy: .public)")
                        // Hydrate when replay cannot bridge the gap or the
                        // dialed endpoint has yet to advertise its capabilities.
                        // A replay gap keeps its previous cursor until hydration
                        // succeeds, so a failed request can ask for that gap again.
                        if !resumed || nativeChatTextOnly == nil {
                            if !resumed {
                                // A restarted harness has a new describedAt clock.
                                // Keep the roster but drop its previous ordering mark.
                                instanceRoster.forgetOrder()
                            }
                            coldHydration: while true {
                                let outcome = try await hydrateSnapshot(using: client)
                                guard isCurrentTranscriptRoute(route) else { continue streamAttempts }
                                switch outcome {
                                case .applied:
                                    if !resumed { state.resetCursor(cursor) }
                                    break coldHydration
                                case .newerState:
                                    // A local action changed state while the
                                    // snapshot loaded.  Fetch again before
                                    // accepting the hello cursor.
                                    continue
                                case .pairingChanged:
                                    return
                                }
                            }
                        } else {
                            refreshChatCapabilities(using: client)
                        }
                        status = .live
                        retryNotificationOnReadyRoute(route.transport)
                        Task { await self.registerDevicePushTokenIfNeeded() }
                        Task { await self.synchronizePushToStartToken() }
                        // Learn the saved opt-in after a cold launch, even when
                        // Settings never opens.  This only reads link state.
                        // Token rotation reaches both hosts after they agree.
                        if let scope = macApprovalLinkScope, scope.bridgeOrigin != nil {
                            Task { [weak self] in
                                guard let self, self.isCurrentMacApprovalLink(scope) else { return }
                                await self.refreshMacApprovalLink()
                            }
                        }
                        // Remember what actually carried the stream for
                        // display and legacy ordering. Typed routes retain
                        // their explicit security priority next launch.
                        rememberWorkingRoute(using: client)
                        refreshConnectionMetadata(using: client, route: route)
                        // Refresh provider marks after reconnect — instances
                        // may have changed while the phone was backgrounded.
                        Task { await self.warmInstanceDriverKinds() }
                        // Jobs only ride the stream as they change, so a
                        // connect, or a reconnect that missed frames, asks
                        // for the whole set once.
                        Task { await self.loadJobs() }
                        // The last frame this phone saw before the gap may
                        // have said a run was in progress — and the restart
                        // that gap likely IS took the connection down with
                        // whatever frame would have said it finished.  Ask
                        // once, here, rather than waiting on the poll loop's
                        // own interval to notice the reconnect happened.
                        if state.macUpdateStatus?.running != nil {
                            Task { await self.loadMacUpdateStatus() }
                        }
                        continue
                    }
                    state.apply(frame)
                    if case let .runtime(event) = frame.frame {
                        refreshNativeApprovals(after: event, using: client, route: route)
                    }
                    if case let .message(threadId, message) = frame.frame,
                       message.role == .bot, message.kind == .text,
                       let bot = state.bot(forThread: threadId),
                       bot.speechDevices?.contains("iphone") == true,
                       speakingDraftOwner == nil, !voiceReplyPaused,
                       UIApplication.shared.applicationState == .active,
                       !(message.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        playVoice(message, threadId: threadId)
                    }
                    if case let .notify(notification) = frame.frame {
                        NotificationCoordinator.shared.deliver(
                            notification, sequence: frame.seq, localPairingID: client.connection.id
                        )
                    }
                    NotificationCoordinator.shared.setBadge(state.unreadCount)
                    state.advance(to: frame.seq)
                    if case .updateStatus = frame.frame {
                        pollMacUpdateWhileRunning()
                    }
                    if case let .instances(fetched, describedAt) = frame.frame {
                        // A pushed roster replaces the cached one, the same as a fetch.
                        applyInstances(fetched, describedAt: describedAt)
                    }
                }
                // Publish anything still held: the state survives the
                // reconnect, and dropping the tail would truncate the reply
                // the reader is watching (BF-2608).
                guard isCurrentTranscriptRoute(route) else { continue streamAttempts }
                flushDeltas()
                // the stream ended without an error — the harness went away
                log.notice("stream ended without an error")
                offlineMessage = "Lost the connection."
            } catch let error as APIError where error.isUnauthorized {
                guard isCurrentTranscriptRoute(route) else { continue streamAttempts }
                // Only a refusal from the additional server drops that one
                // pairing and continues the walk to the Mac.
                if client.connection.id != connection?.id,
                   client.connection.id == connection?.bridgeConnection?.id {
                    log.notice("server pairing refused: unauthorized, dropping it")
                    dropServerPairing()
                    adoptWalk()
                    continue
                }
                log.error("stream refused: unauthorized")
                status = .unauthorized
                return
            } catch {
                // backgrounding cancels the stream on purpose; that is not a
                // failure to report, and it must not be retried
                if Task.isCancelled || error is CancellationError {
                    log.info("stream closed by us")
                    return
                }
                guard isCurrentTranscriptRoute(route) else { continue streamAttempts }
                log.error("stream failed: \(error.localizedDescription, privacy: .public)")
                isGatewayFailure = ConnectionAdvice.isGatewayOutage(error)
                offlineMessage = failureMessage(for: error)
            }

            if Task.isCancelled { return }
            // 1s, 2s, 4s… to 15s ordinarily; the cap raises to 60s, with
            // ±25% jitter throughout, once `isGatewayFailure` has been true
            // for `ReconnectBackoff.gatewayEscalationThreshold` attempts in
            // a row — Cloudflare answering every attempt with a
            // 502/503/530-family status, which means the Mac's sidecar has
            // nothing listening rather than an ordinary network blip.  That
            // same run of failures is what flips the status to
            // `.macOffline` so the banner stops implying a quick retry will
            // help (IO11).
            let delay = reconnectBackoff.recordFailure(isGatewayFailure: isGatewayFailure)
            status = reconnectBackoff.isMacLikelyOffline ? .macOffline : .offline(offlineMessage ?? "Lost the connection.")
            try? await Task.sleep(nanoseconds: UInt64((delay * 1_000_000_000).rounded()))
        }
    }

    private func refreshChatCapabilities(using requestClient: CompanionClient) {
        guard nativeChatTextOnly == nil, chatCapabilityRefreshTask == nil,
              client?.connection.id == requestClient.connection.id,
              client?.connection.baseURL == requestClient.connection.baseURL else { return }
        let generation = chatRouteGeneration
        chatCapabilityRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.chatRouteGeneration == generation { self.chatCapabilityRefreshTask = nil }
            }
            // The stream and the composer share one probe. A later action can
            // try again if both attempts leave the capability unknown.
            for attempt in 0..<2 {
                do {
                    if attempt > 0 { try await Task.sleep(for: .milliseconds(250)) }
                    try Task.checkCancellation()
                    guard self.chatRouteGeneration == generation, self.nativeChatTextOnly == nil else { return }
                    let capabilities = try await requestClient.chatCapabilities()
                    try Task.checkCancellation()
                    guard self.chatRouteGeneration == generation, self.nativeChatTextOnly == nil else { return }
                    self.supportsDirectConversationSend = capabilities.supportsDirectConversationSend
                    self.supportsNativeTextFileSend = capabilities.supportsNativeTextFileSend
                    self.nativeChatTextOnly = capabilities.nativeChatTextOnly
                    self.supportsNativeBotProfile = capabilities.supportsNativeBotProfile
                    return
                } catch let error as APIError {
                    switch error {
                    case .transport: break
                    case let .status(code, _) where code == 408 || code == 429 || (500...599).contains(code): break
                    default: return
                    }
                } catch {
                    return
                }
            }
        }
    }

    /// Fetch and apply one fleet snapshot without crossing either mutable
    /// boundary: a live reducer update or a pairing/client replacement.
    private func hydrateSnapshot(using requestClient: CompanionClient? = nil) async throws -> SnapshotHydrationOutcome {
        guard let requestClient = requestClient ?? client, let route = transcriptRoute,
              client?.connection.id == requestClient.connection.id,
              client?.connection.baseURL == requestClient.connection.baseURL else { return .pairingChanged }
        let hydrationToken = state.hydrationToken
        let previousBots = state.bots
        let previousRooms = state.rooms
        let previousMessages = state.messages
        let previousHasMore = state.hasMore
        let previousPending = state.pendingQueued
        let fleet: Fleet
        do {
            fleet = try await requestClient.fleet(messages: 1)
        } catch {
            try Task.checkCancellation()
            guard isCurrentTranscriptRoute(route) else { return .pairingChanged }
            throw error
        }
        try Task.checkCancellation()
        guard isCurrentTranscriptRoute(route) else { return .pairingChanged }
        supportsNativeTextFileSend = fleet.supportsNativeTextFileSend
        if nativeChatTextOnly == nil {
            supportsDirectConversationSend = fleet.supportsDirectConversationSend
            nativeChatTextOnly = fleet.nativeChatTextOnly
        }
        supportsNativeBotProfile = fleet.supportsNativeBotProfile
        guard state.hydrate(fleet, ifUnchangedSince: hydrationToken) else { return .newerState }
        transcriptExportRosterAuthority = route.authority
        // Keep chats readable even if this one capability is malformed. A malformed
        // advertisement cannot authorize the unconditional legacy save.
        invalidRecordingAuthority = fleet.recordingReviewCapabilityMalformed ? route.authority : nil
        // A later partial roster cannot downgrade the same pairing to an unconditional write.
        if fleet.supportsScopedRecordingReview || scopedRecordingAuthority != route.authority {
            scopedRecordingAuthority = fleet.supportsScopedRecordingReview ? route.authority : nil
        }
        log.info("hydrated \(fleet.bots.count, privacy: .public) bots, \(fleet.groups.count, privacy: .public) rooms")
        NotificationCoordinator.shared.setBadge(state.unreadCount)
        return .applied(changed:
            previousBots != state.bots ||
            previousRooms != state.rooms ||
            previousMessages != state.messages ||
            previousHasMore != state.hasMore ||
            previousPending != state.pendingQueued
        )
    }

    // MARK: - Which address to dial

    var selectedHostLastReached: Date? {
        guard let pairing = connection?.pairing(activeID: client?.connection.id) else { return nil }
        return lastReached(pairing)
    }

    func lastReached(_ pairing: Connection) -> Date? {
        guard pairing.id == connection?.id || pairing.id == connection?.bridgeConnection?.id else { return nil }
        return hostContacts.lastReached(pairing.id)
    }

    private func recordHostContact(for pairing: SendPairing, minimumInterval: TimeInterval = 0) {
        guard holdsSendPairing(pairing),
              let updated = hostContacts.recordingResponse(from: pairing.id, minimumInterval: minimumInterval) else { return }
        hostContacts = updated
    }

    /// The host selected for this session, with the saved pairing name during restore.
    var selectedHostName: String? {
        dialedHostName ?? connection?.name
    }

    /// The name on the active dial, without the saved-pairing restore fallback.
    var dialedChatHostName: String? { dialedHostName }

    /// Host kind follows the pairing in use, including a server in the
    /// primary slot and a server-only pairing restored before the stream starts.
    var isUsingDirectServerRoute: Bool {
        connection?.pairing(activeID: client?.connection.id).isServerPairing == true
    }

    var supportsMacHostControls: Bool {
        connection?.pairing(activeID: client?.connection.id).supportsMacControls == true
    }

    /// Lets the user switch between connecting directly to the paired server
    /// first (falling back to the Mac) vs letting the Mac's placement decide.
    func setPreferDirectServer(_ prefer: Bool) {
        guard var mac = connection, mac.allowsAdditionalServerPairing, mac.bridgeConnection != nil else { return }
        let nextValue: Bool? = prefer ? true : nil
        guard mac.preferDirectServer != nextValue else { return }
        let followedBefore = mac.prefersBridge
        mac.preferDirectServer = nextValue
        connection = mac
        CompanionConnectionStore.saveConnectionData(try? JSONEncoder().encode(mac))
        guard mac.prefersBridge != followedBefore else { return }
        adoptWalk()
        restartStream()
        connect()
    }

    /// The client for one route of the walk: the pairing that owns the route
    /// and the token that belongs to that pairing and to nothing else. Nil
    /// when that token is not in hand.
    private func makeClient(dialing candidate: CompanionEndpoint) -> CompanionClient? {
        guard let dial = connection?.pairedDial(to: candidate),
              let routeToken = dial.token(primary: token, additionalServer: bridgeToken) else { return nil }
        return CompanionClient(connection: dial.connection, token: routeToken)
    }

    /// Starts the walk again from its first route, which is the server's
    /// when the Mac runs `serverFirst` and this phone is paired with one.
    private func adoptWalk() {
        guard let connection else { return }
        let walk = connection.syncEndpoints
        // The walk starts at its first route whose token is in hand. Under
        // serverFirst with the server's token still unread that is the Mac's,
        // and the server's routes follow it rather than lead.
        let dialable = walk.firstIndex { makeClient(dialing: $0) != nil }
        let ordered = dialable.map { index in
            [walk[index]] + walk.enumerated().filter { $0.offset != index }.map(\.element)
        } ?? walk
        rotation = CandidateRotation(endpoints: ordered)
        if let first = rotation.currentEndpoint, let made = makeClient(dialing: first) {
            client = made
        }
    }

    /// Forgets the pairing with the server and its token. The Mac's pairing
    /// is untouched. The walk and the client are the caller's to rebuild.
    private func dropServerPairing() {
        guard var mac = connection, let server = mac.bridgeConnection else { return }
        Keychain.remove(server.id)
        hostContacts = hostContacts.forgetting(server.id)
        forgetServerSendState(for: server.id)
        forgetPushTokenReceipt(for: server.id)
        bridgeToken = nil
        mac.bridgeConnection = nil
        mac.preferDirectServer = nil
        connection = mac
        CompanionConnectionStore.saveConnectionData(try? JSONEncoder().encode(mac))
    }

    /// Holds a fresh pairing with the server's bridge beside the Mac's. The
    /// walk follows the server from now on when the Mac runs `serverFirst` or
    /// when `preferDirectServer` is enabled on this iPhone.
    private func adoptServerPairing(_ server: Connection, token: String, preferDirectServer: Bool?) throws {
        guard var mac = connection, mac.allowsAdditionalServerPairing, server.isServerPairing else {
            throw CancellationError()
        }
        try Keychain.save(token, for: server.id)
        hostContacts = hostContacts.retaining([mac.id])
        if let previousID = mac.bridgeConnection?.id {
            forgetServerSendState(for: previousID)
            if previousID != server.id { forgetPushTokenReceipt(for: previousID) }
        }
        bridgeToken = token
        mac.bridgeConnection = server
        if let preferDirectServer {
            mac.preferDirectServer = preferDirectServer ? true : nil
        }
        connection = mac
        CompanionConnectionStore.saveConnectionData(try? JSONEncoder().encode(mac))
        pairingInvite = CompanionPairingInvitePolicy.nextInvite(
            current: pairingInvite,
            after: .pairingSucceeded
        )
        // The walk starts again from its first route, which is the server's
        // when the Mac runs server-first. A stream that moves to the server
        // cannot resume the Mac's cursor: that costs one hydrate, as a
        // restart does.
        newestServerOffer = nil
        adoptWalk()
        restartStream()
        connect()
    }

    private func forgetServerSendState(for pairingID: String) {
        forgetHomeChat(for: pairingID)
        bridgeSendGeneration &+= 1
        revokeInactiveMacArtwork()
        hostStateCache.forget(pairingID: pairingID)
        rejectedSendDrafts = rejectedSendDrafts.filter { $0.key.pairing.id != pairingID }
        questionDrafts.forget(pairingID: pairingID)
        if client?.connection.id == pairingID {
            state.pendingQueued.removeAll()
            state.consumedQueueIds.removeAll()
        }
    }

    /// Pairs with the server whose code was offered. The Mac's pairing stays.
    /// Takes the offer itself and not the session's copy of it, which the
    /// alert that asked clears as it closes.
    func pairWithOfferedServer(_ offer: PairingInvite) async {
        // A tap on an offer a newer one replaced is ignored; the newer one is
        // still offered.
        guard let offeredPairing = newestServerOffer, offer == offeredPairing.invite,
              offeredPairing.origin == pairingOrigin else { return }
        if serverPairingOffer == offer { serverPairingOffer = nil }
        do {
            try await redeemPairing(
                with: offer.connection,
                credential: offer.credential,
                deviceName: PairingView.deviceName(),
                pairRequestId: UUID().uuidString,
                target: .offeredServer(offeredPairing)
            )
        } catch is CancellationError {
            return
        } catch {
            guard offeredPairing == newestServerOffer, offeredPairing.origin == pairingOrigin else { return }
            actionError = "\(error.localizedDescription)\u{00A0} Open BotFleet → Settings → Phone on your Mac and scan the server's code again."
        }
    }

    /// Reads the server's token again when the keychain was locked for it,
    /// off the main thread as at launch.
    private func readTheServersTokenAgain() {
        guard serverTokenUnread, let id = connection?.bridgeConnection?.id else { return }
        Task { [weak self] in
            let read = await Task.detached(priority: .userInitiated) { () -> CompanionLaunchTokenRead in
                assert(!Thread.isMainThread)
                return Self.readLaunchToken(id)
            }.value
            // The pairing can change while the keychain answers: a sign-out,
            // a removal or a new pairing. A read of another pairing is dropped.
            guard let self, self.connection?.bridgeConnection?.id == id else { return }
            self.adoptServerToken(read)
        }
    }

    private func adoptServerToken(_ read: CompanionLaunchTokenRead) {
        switch read {
        case let .token(server):
            serverTokenUnread = false
            bridgeToken = server
            // Under server-first the server leads from now on, so the stream
            // moves to it.
            guard connection?.prefersBridge == true else { return }
            adoptWalk()
            restartStream()
            connect()
        case .missing:
            serverTokenUnread = false
            let onServer = client?.connection.id == connection?.bridgeConnection?.id
            dropServerPairing()
            adoptWalk()
            // A stream that was on the server's route moves at once; one on
            // the Mac's, which is the usual case with no token in hand, goes on.
            if onServer {
                restartStream()
                connect()
            }
        case .unavailable:
            // Still locked: tried again the next time the app comes forward.
            break
        }
    }

    /// Asks the Mac, once per reconnect, which placement it runs while the
    /// phone is following the server. A Mac that changed its mode would
    /// otherwise not be heard until its route failed. A Mac that is asleep
    /// does not answer, and the mode last heard stands.
    private func askTheMacItsPlacement() {
        guard let mac = connection, mac.supportsMacControls, let token, let route = mac.orderedEndpoints.first,
              let dialedMac = mac.dialingOwnRoute(route) else { return }
        let asking = CompanionClient(connection: dialedMac, token: token)
        let askedFor = mac.id
        // One ask at a time: a reconnect cancels the one before it, so a slow
        // answer never lands over a newer one.
        placementProbe?.cancel()
        placementProbe = Task { [weak self] in
            guard let metadata = try? await asking.connectionMetadata() else { return }
            self?.heardTheMacsPlacement(metadata, askedFor: askedFor)
        }
    }

    private func heardTheMacsPlacement(_ metadata: CompanionConnectionMetadata, askedFor: String) {
        // The pairing can change while the Mac answers. An answer about
        // another pairing is dropped, and so is one that says what is already
        // known, so nothing moves unless the mode did.
        guard var updated = connection, updated.id == askedFor, updated.supportsMacControls, !metadata.isBridge,
              let placement = metadata.placement,
              placement != updated.placement else { return }
        let followed = updated.prefersBridge
        updated.reconcile(metadata)
        connection = updated
        CompanionConnectionStore.saveConnectionData(try? JSONEncoder().encode(updated))
        // Whether the server leads changed, so the stream moves at once.
        guard updated.prefersBridge != followed else { return }
        adoptWalk()
        restartStream()
        connect()
    }

    /// Declines the server's code. Nothing is paired.
    func declineServerPairing() {
        serverPairingOffer = nil
    }

    /// Forgets the pairing with the server, and its token. The Mac's pairing
    /// is untouched, and the walk goes back to the Mac's routes.
    func forgetServerPairing() {
        serverPairingOffer = nil
        newestServerOffer = nil
        dropServerPairing()
        adoptWalk()
        restartStream()
        connect()
    }

    /// Whether this phone would follow a server if it were paired with one:
    /// the Mac has said it runs `serverFirst`, and no server is paired.
    var suggestsServerPairing: Bool {
        connection?.allowsAdditionalServerPairing == true && connection?.placement == .serverFirst
            && connection?.bridgeConnection == nil
    }

    /// Turn a stream failure into advice a person can act on — and, when the
    /// failure is about the address rather than the pairing, move the dial to
    /// the next stored host so the retry that follows tries somewhere new.
    /// A 401 never reaches here: the unauthorized path returns above, which
    /// is what keeps a token problem from masquerading as an address walk.
    private func failureMessage(for error: Error) -> String {
        guard let connection else { return error.localizedDescription }
        let failedHostKind: CompanionHostKind = isUsingDirectServerRoute ? .server : .mac
        let failed = rotation.currentEndpoint ?? connection.activeEndpoint ??
            CompanionEndpoint.direct(host: connection.host, port: connection.port, priority: 10_000)
        var next: String?
        var proposed = rotation
        if proposed.advanceEndpoint(after: error) != nil {
            for _ in 0..<proposed.count {
                if let candidate = proposed.currentEndpoint, candidate.url != failed?.url,
                   let rebuilt = makeClient(dialing: candidate) {
                    rotation = proposed
                    client = rebuilt
                    next = candidate.displayAddress
                    log.info("advancing to companion route \(candidate.url, privacy: .public)")
                    break
                }
                proposed.advanceEndpoint()
            }
        }
        if let urlError = error as? URLError {
            return ConnectionAdvice.message(
                for: urlError.code,
                host: failed?.displayAddress ?? connection.host,
                port: failed?.port ?? connection.port,
                hostKind: failedHostKind,
                tryingNext: next
            )
        }
        if let apiError = error as? APIError,
           case let .status(code, _) = apiError,
           ConnectionAdvice.shouldTryAnotherRoute(after: error) {
            return ConnectionAdvice.message(
                forGatewayStatus: code,
                host: failed?.displayAddress ?? connection.host,
                tryingNext: next
            )
        }
        return error.localizedDescription
    }

    /// Persist the route that carried a live stream. Legacy host lists promote
    /// it for the next launch; typed lists keep their explicit policy order.
    private func rememberWorkingRoute(using sourceClient: CompanionClient) {
        guard let winner = sourceClient.connection.activeEndpoint ?? rotation.currentEndpoint,
              var updated = connection else { return }
        if var server = updated.bridgeConnection, server.id != updated.id, server.id == sourceClient.connection.id {
            guard server.activeEndpoint?.url != winner.url else { return }
            server.promote(winner)
            updated.bridgeConnection = server
        } else {
            guard updated.id == sourceClient.connection.id, updated.activeEndpoint?.url != winner.url else { return }
            updated.promote(winner)
        }
        connection = updated
        CompanionConnectionStore.saveConnectionData(try? JSONEncoder().encode(updated))
    }

    /// Learn the role and routes from the same origin as the authenticated
    /// stream. The endpoint response replaces the snapshot; failure is
    /// deliberately non-fatal because older
    /// sidecars return 404 and a transient refresh error must not tear down a
    /// perfectly healthy event stream.
    private func refreshConnectionMetadata(using sourceClient: CompanionClient, route: TranscriptRoute) {
        guard let connectionID = connection?.id else { return }
        let workingEndpoint = sourceClient.connection.activeEndpoint ?? rotation.currentEndpoint
        endpointRefreshTask?.cancel()
        endpointRefreshTask = Task { [weak self] in
            do {
                let metadata = try await sourceClient.connectionMetadata()
                try Task.checkCancellation()
                guard let self,
                      self.connection?.id == connectionID,
                      self.isCurrentTranscriptRoute(route),
                      self.client?.connection.id == sourceClient.connection.id,
                      self.client?.connection.baseURL == sourceClient.connection.baseURL,
                      var updated = self.connection
                else { return }

                // The answer belongs to the pairing that gave it: the Mac
                // says its placement and its routes, the server its routes.
                if let server = updated.bridgeConnection, server.id != updated.id, server.id == sourceClient.connection.id {
                    var refreshed = server
                    refreshed.reconcile(metadata)
                    updated.bridgeConnection = refreshed
                } else {
                    guard updated.id == sourceClient.connection.id else { return }
                    updated.reconcile(metadata)
                }
                self.connection = updated
                CompanionConnectionStore.saveConnectionData(try? JSONEncoder().encode(updated))
                self.liveActivityPairing = metadata.approvalPairingId
                    .flatMap { LiveActivityPairingAlias(savedConnectionID: sourceClient.connection.id, authenticatedDeviceID: $0) }
                    .map { VerifiedLiveActivityPairing(route: route, alias: $0) }

                // Keep the currently live route first until this stream ends.
                // CandidateRotation applies the same no-downgrade policy used
                // by pairing, while the saved connection uses advertised
                // security priorities on the next launch.
                let liveRoutes = workingEndpoint.map { route in
                    [route] + updated.syncEndpoints.filter { $0.url != route.url }
                } ?? updated.syncEndpoints
                self.rotation = CandidateRotation(endpoints: liveRoutes)
                // While the phone follows the server, the Mac is asked once
                // which placement it runs: the server's answer never says.
                if updated.supportsMacControls, updated.bridgeConnection?.id == sourceClient.connection.id {
                    self.askTheMacItsPlacement()
                }
                log.info("refreshed \(metadata.endpoints.count, privacy: .public) companion routes")
            } catch is CancellationError {
                return
            } catch {
                log.debug("endpoint refresh unavailable: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    /// Replace the stored address by hand, keeping the pairing and its token.
    /// False when the text does not parse as a host or host:port.
    @discardableResult
    func updateAddress(_ text: String) -> Bool {
        guard var updated = connection, let parsed = Connection.parse(text) else { return false }
        guard let endpoint = parsed.activeEndpoint ?? CompanionEndpoint.direct(
            host: parsed.host,
            port: parsed.port,
            priority: 0
        ) else { return false }
        if updated.isAdditionalBridgeRoute(endpoint), var server = updated.bridgeConnection {
            // The typed address is the server's own: it moves the server's
            // route, and the Mac's pairing, routes and token stay out of it.
            if server.baseURL != endpoint.baseURL { hostContacts = hostContacts.forgetting(server.id) }
            server.resetRoutePolicy(selecting: endpoint)
            updated.bridgeConnection = server
        } else {
            if updated.baseURL != endpoint.baseURL { hostContacts = hostContacts.forgetting(updated.id) }
            updated.resetRoutePolicy(selecting: endpoint)
        }
        connection = updated
        CompanionConnectionStore.saveConnectionData(try? JSONEncoder().encode(updated))
        // The typed route is dialed with the token of its own pairing. A
        // route whose token is not in hand is not dialed: the walk then
        // starts at its first route that has one, and the client follows it.
        if makeClient(dialing: endpoint) != nil {
            rotation = CandidateRotation(endpoints: [endpoint] + updated.syncEndpoints.filter { $0.url != endpoint.url })
            client = makeClient(dialing: endpoint)
        } else {
            adoptWalk()
        }
        // Dial the new address now rather than on the next backoff tick —
        // someone who just typed an address is watching the banner.
        restartStream()
        connect()
        return true
    }

    /// Commands the engine offers for this conversation.  Nil when the menu
    /// could not be read, which the meter treats as "not offered".
    func contextCommands(botId: String, threadId: String) async -> [ContextMeterMath.Command]? {
        guard let client else { return nil }
        do {
            return try await client.contextCommands(botId: botId, threadId: threadId, surface: "ios")
        } catch {
            return nil
        }
    }

    /// Start compacting.  Nil means it started.  A string is the reason it did not.
    func compactSession(botId: String, commandId: String, threadId: String) async -> String? {
        guard let client else { return ContextMeterMath.unavailable }
        do {
            try await client.runContextCommand(botId: botId, id: commandId, threadId: threadId, surface: "ios")
            return nil
        } catch {
            let message = (error as? LocalizedError)?.errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let message, !message.isEmpty { return message }
            return ContextMeterMath.unavailable
        }
    }

    // MARK: - Actions
    //
    // Each of these does the thing and lets the event stream deliver the
    // result. The one exception is the user's own send: the draft clears
    // immediately, so a pending row stands in until the matching `message`
    // frame (or 202 queueId) lands. Everything else still waits on the
    // harness so the phone does not invent a second fold.

    struct MessageSendOutcome: Sendable {
        let ok: Bool
        let clientNonce: String
        let queued: Bool
        let deliveryUnconfirmed: Bool

        init(ok: Bool, clientNonce: String, queued: Bool = false, deliveryUnconfirmed: Bool = false) {
            self.ok = ok
            self.clientNonce = clientNonce
            self.queued = queued
            self.deliveryUnconfirmed = deliveryUnconfirmed
        }
    }

    struct RejectedSendDraft: Identifiable {
        let id: String
        let text: String
        let attachments: [PendingChatAttachment]
        let recording: (data: Data, transcript: String)?
        var nativeTextFile: PendingChatAttachment? = nil
    }

    private struct SendDestination: Hashable {
        let pairing: SendPairing
        private let room: Bool
        private let ownerID: Data
        private let threadKey: Data
        var threadID: String { String(decoding: threadKey, as: UTF8.self) }

        init(_ target: TranscriptTarget) {
            pairing = target.route.authority.pairing
            switch target.owner {
            case .bot(let id): room = false; ownerID = Data(id.utf8)
            case .room(let id): room = true; ownerID = Data(id.utf8)
            }
            threadKey = Data(target.threadID.utf8)
        }
    }

    private struct QueueCancellation: Hashable {
        let origin: SendDestination
        let queueID: String
    }

    private func checkChatRoute(_ generation: Int) -> Bool {
        guard !Task.isCancelled else { return false }
        guard chatRouteGeneration == generation, client != nil else {
            actionError = "The connection changed. Try again on the current host."
            return false
        }
        return true
    }

    /// Wait for a confirmed capability before uploading media or asking the
    /// host to queue. Actions share the stream's probe or start a fresh one.
    private func allowsLegacyChatAction(
        on generation: Int, unsupported: String, waiting: String
    ) async -> Bool {
        guard client != nil else {
            if !Task.isCancelled { actionError = waiting }
            return false
        }
        guard checkChatRoute(generation) else { return false }
        if nativeChatTextOnly == nil { await waitBrieflyForChatCapabilities(on: generation) }
        guard checkChatRoute(generation) else { return false }
        switch nativeChatTextOnly {
        case .some(true):
            actionError = unsupported
        case nil:
            actionError = waiting
        case .some(false):
            return true
        }
        return false
    }

    private func waitBrieflyForChatCapabilities(on generation: Int) async {
        guard generation == chatRouteGeneration, nativeChatTextOnly == nil,
              !Task.isCancelled, let client else { return }
        refreshChatCapabilities(using: client)
        let (updates, continuation) = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let subscription = $nativeChatTextOnly.compactMap { $0 }.sink { continuation.yield($0) }
        defer {
            subscription.cancel()
            continuation.finish()
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in updates { return } }
            group.addTask { try? await Task.sleep(for: .seconds(1)) }
            await group.next()
            group.cancelAll()
        }
    }

    func allowsRecordingStart(on generation: Int) async -> Bool {
        await allowsLegacyChatAction(
            on: generation, unsupported: "This Mac accepts text messages only.",
            waiting: "Wait for the connection before starting a recording."
        )
    }

    func allowsComposerSend(
        on generation: Int, hasAttachments: Bool, hasRecording: Bool,
        busyDelivery: String?, intoOtherConversation: Bool
    ) async -> Bool {
        if hasRecording {
            return await allowsLegacyChatAction(
                on: generation, unsupported: "This Mac accepts text messages only.\u{00A0} Your recording is still here.",
                waiting: "Wait for the connection before sending your recording."
            )
        }
        if hasAttachments {
            return await allowsLegacyChatAction(
                on: generation, unsupported: "This Mac accepts text messages only.\u{00A0} Your attachments are still here.",
                waiting: "Wait for the connection before sending attachments."
            )
        }
        if busyDelivery != nil {
            return await allowsLegacyChatAction(
                on: generation, unsupported: "This Mac cannot queue messages yet.",
                waiting: "Wait for the connection before queueing a message."
            )
        }
        guard checkChatRoute(generation) else { return false }
        guard intoOtherConversation, nativeChatTextOnly == nil else { return true }
        await waitBrieflyForChatCapabilities(on: generation)
        guard checkChatRoute(generation) else { return false }
        if nativeChatTextOnly != nil { return true }
        actionError = "Wait for the connection before sending into another conversation."
        return false
    }

    func nativeTextFileTarget(for chat: Chat, threadID: String) -> TranscriptTarget? {
        guard let route = transcriptRoute else { return nil }
        let target = TranscriptTarget(route: route, owner: .init(chat), threadID: threadID)
        return nativeTextFileBot(in: target) != nil ? target : nil
    }

    private func nativeTextFileBot(in target: TranscriptTarget) -> Bot? {
        guard status == .live, nativeChatTextOnly == true, supportsNativeTextFileSend,
              !isUsingDirectServerRoute, holdsSendPairing(target.route.authority.pairing),
              isCurrentTranscriptRoute(target.route), transcriptExportRosterAuthority == target.route.authority,
              case let .bot(id) = target.owner,
              ConversationImage.isRouteID(id), ConversationImage.isRouteID(target.threadID),
              state.viewingThreadId(forBotId: id) == nil else { return nil }
        let matches = state.bots.filter { $0.id.utf8.elementsEqual(id.utf8) }
        guard matches.count == 1, let bot = matches.first,
              bot.threadId.utf8.elementsEqual(target.threadID.utf8),
              bot.hidden != true, !bot.isOff, bot.busy != true,
              bot.activeLeafId == nil, bot.inflightThreadId == nil else { return nil }
        let primaryTasks = (bot.tasks ?? []).filter { $0.threadId.utf8.elementsEqual(target.threadID.utf8) }
        guard primaryTasks.count <= 1, primaryTasks.first?.archivedAt == nil else { return nil }
        return bot
    }

    func ownsFileDraft(_ origin: TranscriptTarget, for chat: Chat, threadID: String) -> Bool {
        guard let route = transcriptRoute, route.authority == origin.route.authority else { return false }
        let visible = TranscriptTarget(route: route, owner: .init(chat), threadID: threadID)
        return SendDestination(origin) == SendDestination(visible)
    }

    func parkFileDraft(_ selection: PendingChatAttachment, text: String, from origin: TranscriptTarget) {
        rememberRejectedDraft(
            RejectedSendDraft(id: UUID().uuidString, text: text, attachments: [], recording: nil, nativeTextFile: selection),
            in: SendDestination(origin)
        )
    }

    func sendNativeTextFile(
        _ selection: PendingChatAttachment, text: String, to target: TranscriptTarget
    ) async -> MessageSendOutcome {
        let localId = UUID().uuidString
        let rejected = RejectedSendDraft(
            id: localId, text: text, attachments: [], recording: nil, nativeTextFile: selection
        )
        guard let bot = nativeTextFileBot(in: target), let client else {
            rememberRejectedDraft(rejected, in: SendDestination(target))
            if isCurrentTranscriptRoute(target.route) {
                actionError = "Wait for the bot’s active chat to be ready before sending your file."
            }
            return MessageSendOutcome(ok: false, clientNonce: localId)
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let file = NativePairedTextFile(selection: selection) else {
            rememberRejectedDraft(rejected, in: SendDestination(target))
            actionError = "Enter a message and choose a UTF-8 text file."
            return MessageSendOutcome(ok: false, clientNonce: localId)
        }
        return await submitPendingSend(
            text, to: .bot(bot), threadId: target.threadID, localId: localId, rawText: text,
            attachments: [selection], nativeFile: (file, target, rejected),
            client: client, routeGeneration: chatRouteGeneration
        )
    }

    @discardableResult
    /// Sends a message.
    ///
    /// `intoConversation` is the conversation on screen when it is not the
    /// bot's active one (BF-2726).  The message goes there:  queued by the
    /// harness while the bot works, and the active conversation is moved
    /// first when the bot is idle.  Without it, the message goes to the
    /// chat's own conversation, as before.
    func send(
        _ text: String,
        to chat: Chat,
        intoConversation viewedThreadId: String? = nil,
        attachments: [PendingChatAttachment] = [],
        recording: (data: Data, transcript: String)? = nil,
        busyDelivery: String? = nil,
        on expectedRouteGeneration: Int? = nil
    ) async -> MessageSendOutcome {
        guard let client else { return MessageSendOutcome(ok: false, clientNonce: "") }
        let routeGeneration = expectedRouteGeneration ?? chatRouteGeneration
        let intoOtherConversation: Bool
        if case .bot(let bot) = chat, let viewedThreadId {
            intoOtherConversation = viewedThreadId != bot.threadId
        } else {
            intoOtherConversation = false
        }
        guard await allowsComposerSend(
            on: routeGeneration, hasAttachments: !attachments.isEmpty, hasRecording: recording != nil,
            busyDelivery: busyDelivery, intoOtherConversation: intoOtherConversation
        ) else { return MessageSendOutcome(ok: false, clientNonce: "") }
        let viewedRoute = intoOtherConversation ? ConversationSendRoute.route(
            hasHarness: true,
            busy: chat.busy,
            supportsDirectConversationSend: supportsDirectConversationSend,
            requiresActiveConversation: recording != nil || busyDelivery == "steer"
        ) : nil
        if viewedRoute == .readOnly {
            actionError = recording != nil
                ? "Wait for the bot to finish before sending the recording."
                : "Open the bot’s active conversation to steer its turn."
            return MessageSendOutcome(ok: false, clientNonce: "")
        }
        var clientNonce = ""
        do {
            var prompt = text
            if !attachments.isEmpty {
                var uploaded: [ChatPromptAttachment] = []
                uploaded.reserveCapacity(attachments.count)
                for item in attachments {
                    guard checkChatRoute(routeGeneration) else { return MessageSendOutcome(ok: false, clientNonce: "") }
                    let saved = try await client.uploadChatAttachment(
                        data: item.data,
                        mime: item.mime,
                        filename: item.name
                    )
                    uploaded.append(ChatPromptAttachment(kind: item.kind, path: saved.path))
                }
                prompt = ChatAttachments.composeMessage(text: text, attachments: uploaded)
            }
            guard !prompt.isEmpty else { return MessageSendOutcome(ok: false, clientNonce: "") }
            let savedRecording: IncomingRecording?
            if let recording {
                guard checkChatRoute(routeGeneration) else { return MessageSendOutcome(ok: false, clientNonce: "") }
                let path = try await client.uploadRecording(recording.data)
                savedRecording = IncomingRecording(path: path, transcript: recording.transcript)
            } else {
                savedRecording = nil
            }
            guard checkChatRoute(routeGeneration) else { return MessageSendOutcome(ok: false, clientNonce: "") }
            var threadId: String
            switch chat {
            case let .bot(bot): threadId = bot.threadId
            case let .room(room): threadId = room.threadId
            }
            let localId = UUID().uuidString
            clientNonce = localId

            // A message typed into another conversation of the bot belongs to
            // that conversation, so it is routed there and not to the active
            // one the person is not looking at.
            if case let .bot(bot) = chat, let viewed = viewedThreadId, let route = viewedRoute {
                switch route {
                case .perContext:
                    // The detached endpoint already queues on the viewed
                    // thread while the bot is busy, even for explicit Queue.
                    return await submitPendingSend(
                        prompt,
                        to: chat,
                        threadId: viewed,
                        perContext: true,
                        localId: localId,
                        rawText: text,
                        attachments: attachments,
                        client: client,
                        routeGeneration: routeGeneration
                    )
                case .switchThenSend:
                    // The bot is idle, so the conversation on screen can
                    // become its active one;  the harness refuses a switch
                    // while it works, which is why the busy case queues.
                    do {
                        let updated = try await client.switchTask(botId: bot.id, threadId: viewed)
                        guard checkChatRoute(routeGeneration) else { return MessageSendOutcome(ok: false, clientNonce: localId) }
                        state.apply(.bot(updated))
                        // The send below goes to the conversation the bot
                        // has just made active, not the one it left.
                        threadId = viewed
                    } catch let apiError as APIError where apiError.isConflict {
                        if chatRouteGeneration == routeGeneration { await refreshAfterTaskConflict() }
                        return MessageSendOutcome(ok: false, clientNonce: localId)
                    } catch {
                        if chatRouteGeneration == routeGeneration { recordActionError(error) }
                        return MessageSendOutcome(ok: false, clientNonce: localId)
                    }
                case .readOnly:
                    return MessageSendOutcome(ok: false, clientNonce: localId)
                }
            }
            return await submitPendingSend(
                prompt,
                to: chat,
                threadId: threadId,
                localId: localId,
                rawText: text,
                attachments: attachments,
                recording: savedRecording,
                draftRecording: recording,
                busyDelivery: busyDelivery,
                client: client,
                routeGeneration: routeGeneration
            )
        } catch let error as APIError where error.isUnauthorized {
            if chatRouteGeneration == routeGeneration { status = .unauthorized }
            return MessageSendOutcome(ok: false, clientNonce: clientNonce)
        } catch {
            if chatRouteGeneration == routeGeneration { recordActionError(error) }
            return MessageSendOutcome(ok: false, clientNonce: clientNonce)
        }
    }

    /// Submit once. Settle the provisional row only in the pairing and
    /// conversation that originated it, even if the current stream moved.
    private func submitPendingSend(
        _ prompt: String,
        to chat: Chat,
        threadId: String,
        perContext: Bool = false,
        localId: String,
        rawText: String,
        attachments: [PendingChatAttachment],
        nativeFile: (file: NativePairedTextFile, target: TranscriptTarget, rejected: RejectedSendDraft)? = nil,
        recording: IncomingRecording? = nil,
        draftRecording: (data: Data, transcript: String)? = nil,
        busyDelivery: String? = nil,
        client: CompanionClient,
        routeGeneration: Int
    ) async -> MessageSendOutcome {
        // No request has left the phone yet.  Preserve a cleared file and
        // caption on the original pairing even if the visible route changed.
        func rejectBeforeSubmission() -> MessageSendOutcome {
            if let nativeFile {
                rememberRejectedDraft(nativeFile.rejected, in: SendDestination(nativeFile.target))
            }
            return MessageSendOutcome(ok: false, clientNonce: localId)
        }
        if nativeChatTextOnly == nil { await waitBrieflyForChatCapabilities(on: routeGeneration) }
        guard checkChatRoute(routeGeneration),
              let target = transcriptTarget(for: chat, threadID: threadId),
              target.route.authority.pairing.id == client.connection.id else {
            return rejectBeforeSubmission()
        }
        guard let nativeChatTextOnly else {
            actionError = "Wait for the connection before sending your message."
            return rejectBeforeSubmission()
        }
        if let nativeFile {
            guard nativeChatTextOnly, target.route == nativeFile.target.route,
                  SendDestination(target) == SendDestination(nativeFile.target),
                  nativeTextFileBot(in: nativeFile.target) != nil else { return rejectBeforeSubmission() }
        }
        let nativeTextFile = nativeFile?.file
        // Native hosts already store this request ID as the message ID and
        // strictly decode the original body. Node accepts a separate receipt.
        let clientNonce = nativeChatTextOnly ? nil : localId
        let origin = SendDestination(target)
        state.rememberPendingSend(
            threadId: threadId,
            id: localId,
            text: prompt,
            queued: false,
            rawText: rawText,
            attachments: attachments,
            delivery: .awaitingReceipt,
            clientNonce: localId
        )
        do {
            let result: SendMessageResult
            switch (chat, nativeTextFile) {
            case (.bot(let bot), .some(let file)):
                result = try await client.sendNativeTextFile(
                    file, text: prompt, toBot: bot.id, threadId: threadId, idempotencyKey: localId
                )
            case (.bot(let bot), nil) where perContext:
                result = try await client.send(
                    text: prompt, toBot: bot.id, otherThread: threadId, idempotencyKey: localId,
                    clientNonce: clientNonce, retryOnTransportFailure: false
                )
            case (.bot(let bot), nil):
                result = try await client.send(
                    text: prompt, toBot: bot.id, threadId: threadId, idempotencyKey: localId,
                    recording: recording, busyDelivery: busyDelivery, clientNonce: clientNonce,
                    retryOnTransportFailure: false
                )
            case (.room(let room), nil):
                result = try await client.send(
                    text: prompt, toRoom: room.id, threadId: threadId, idempotencyKey: localId,
                    recording: recording, clientNonce: clientNonce, retryOnTransportFailure: false
                )
            case (.room, .some):
                throw APIError.badURL
            }
            let matchesThread = result.threadId.map { $0 == threadId } ?? true
            let queued = matchesThread && result.queued == true && result.queueId?.isEmpty == false
            withOriginSendState(origin.pairing) { state in
                if matchesThread, let ignored = result.ignored, !ignored.isEmpty {
                    state.cancelPendingQueued(threadId: threadId, queueId: localId)
                } else if queued, let queueID = result.queueId {
                    state.promotePendingSend(threadId: threadId, from: localId, to: queueID)
                } else if matchesThread, let messageID = result.messageId, !messageID.isEmpty {
                    state.rekeyPendingSend(threadId: threadId, from: localId, to: messageID)
                } else {
                    state.markPendingSendUnconfirmed(threadId: threadId, id: localId)
                }
            }
            return MessageSendOutcome(ok: matchesThread, clientNonce: localId, queued: queued, deliveryUnconfirmed: !matchesThread)
        } catch {
            let apiError = error as? APIError
            // The paired host may lose authorization after accepting the turn.
            // Its admission failures and gateway timeouts can also follow a commit.
            let httpStatus = apiError?.statusCode
            let nativeReceiptMayBeLost = nativeTextFile != nil && httpStatus.map {
                $0 == 401 || $0 == 408 || (500...599).contains($0)
            } == true
            if isCancellation(error) || apiError?.isAmbiguousSendFailure == true || nativeReceiptMayBeLost {
                withOriginSendState(origin.pairing) { state in
                    state.markPendingSendUnconfirmed(threadId: threadId, id: localId)
                }
                if nativeTextFile != nil, apiError?.isUnauthorized == true, isCurrentTranscriptRoute(target.route) {
                    status = .unauthorized
                }
                return MessageSendOutcome(ok: false, clientNonce: localId, deliveryUnconfirmed: true)
            }
            withOriginSendState(origin.pairing) { state in
                state.cancelPendingQueued(threadId: threadId, queueId: localId)
            }
            if let nativeFile {
                rememberRejectedDraft(nativeFile.rejected, in: SendDestination(nativeFile.target))
            }
            if isCurrentTranscriptRoute(target.route) {
                if apiError?.isUnauthorized == true {
                    status = .unauthorized
                } else {
                    if apiError?.isConflict == true { await refreshAfterTaskConflict() }
                    if isCurrentTranscriptRoute(target.route) { recordActionError(error) }
                }
            } else if nativeTextFile == nil, transcriptRoute?.authority.pairing != origin.pairing {
                rememberRejectedDraft(
                    RejectedSendDraft(id: localId, text: rawText, attachments: attachments, recording: draftRecording),
                    in: origin
                )
            }
            return MessageSendOutcome(ok: false, clientNonce: localId)
        }
    }

    /// Keep the APNs token for whichever pairing the connection dials next.
    func registerPushToken(_ hex: String) async {
        devicePushToken = hex
        // The old receipt used the primary endpoint even when the request
        // went to the bridge. Discard it and let each pairing confirm once.
        UserDefaults.standard.removeObject(forKey: Self.legacyPostedPushTokenKey)
        await registerDevicePushTokenIfNeeded()
        await refreshMacApprovalLinkTokensIfEnabled()
    }

    private var pushTokenReceipts: PushTokenRegistration {
        UserDefaults.standard.data(forKey: Self.postedPushTokenKey)
            .flatMap { try? JSONDecoder().decode(PushTokenRegistration.self, from: $0) }
            ?? PushTokenRegistration()
    }

    private func savePushTokenReceipts(_ receipts: PushTokenRegistration) {
        guard let data = try? JSONEncoder().encode(receipts) else { return }
        UserDefaults.standard.set(data, forKey: Self.postedPushTokenKey)
    }

    private func forgetPushTokenReceipt(for pairingID: String) {
        var receipts = pushTokenReceipts
        receipts.forget(pairingID: pairingID)
        savePushTokenReceipts(receipts)
    }

    private func hasPushTokenPairing(_ pairingID: String) -> Bool {
        connection?.id == pairingID || connection?.bridgeConnection?.id == pairingID
    }

    private func registerDevicePushTokenIfNeeded() async {
        pushRegistrationRequested = true
        guard !pushRegistrationRunning else { return }
        pushRegistrationRunning = true
        defer { pushRegistrationRunning = false }

        // Reconnects and token rotation can arrive during a POST. Serializing
        // requests prevents an earlier token from overwriting a newer one.
        while pushRegistrationRequested {
            pushRegistrationRequested = false
            guard let hex = devicePushToken, let client, let endpoint = client.connection.baseURL else { continue }
            let pairingID = client.connection.id
            let generation = pairingGeneration
            guard hasPushTokenPairing(pairingID),
                  pushTokenReceipts.shouldPost(hex, pairingID: pairingID) else { continue }

            do {
                try await client.registerPushToken(hex)
                guard pairingGeneration == generation,
                      hasPushTokenPairing(pairingID)
                else { continue }
                // A route change can leave a successful request in flight
                // for the previous host. Credit only the pairing it reached.
                var receipts = pushTokenReceipts
                receipts.recordSuccess(hex, pairingID: pairingID)
                savePushTokenReceipts(receipts)
            } catch let error as APIError where error.isUnauthorized {
                guard pairingGeneration == generation, hasPushTokenPairing(pairingID),
                      self.client?.connection.id == pairingID,
                      self.client?.connection.baseURL == endpoint else { continue }
                if connection?.bridgeConnection?.id == pairingID {
                    forgetServerPairing()
                } else {
                    status = .unauthorized
                }
            } catch {
                // Leave the receipt unchanged so the next connection can retry.
            }
        }
    }

    func synchronizePushToStartToken(_ token: String? = nil) async {
        await pushToStartRegistration.synchronize(token: token) { hex in
            guard self.status == .live, let client = self.client,
                  self.hasPushTokenPairing(client.connection.id) else { return }
            try await client.registerLiveActivityToken(hex, kind: .pushToStart)
        }
        await refreshMacApprovalLinkTokensIfEnabled()
    }

    // MARK: - Mac Approval Relay

    struct MacApprovalLinkScope: Hashable, Sendable {
        fileprivate let mac: SendPairing
        fileprivate let bridge: SendPairing
        fileprivate let macEndpoints: [CompanionEndpoint]
        fileprivate let bridgeEndpoints: [CompanionEndpoint]

        fileprivate var secureBridgeEndpoint: CompanionEndpoint? {
            bridgeEndpoints.first { MacApprovalLink.canonicalBridgeOrigin($0.url) != nil }
        }

        fileprivate var bridgeOrigin: String? {
            secureBridgeEndpoint.flatMap { MacApprovalLink.canonicalBridgeOrigin($0.url) }
        }
    }

    private struct MacApprovalLinkResult {
        let scope: MacApprovalLinkScope
        let status: MacApprovalLink.Status
        var error: String? = nil
    }

    private struct MacApprovalLinkOperation: Equatable {
        let id = UUID()
        let scope: MacApprovalLinkScope
    }

    private struct MacApprovalLinkTokens: Equatable {
        let alert: String?
        let start: String?

        var kind: MacApprovalLink.TokenKind? {
            if start != nil { return .pushToStart }
            return alert == nil ? nil : .alert
        }
    }

    var macApprovalLinkScope: MacApprovalLinkScope? {
        guard let mac = connection, mac.allowsAdditionalServerPairing,
              let bridge = mac.bridgeConnection, bridge.isServerPairing, bridge.id != mac.id else { return nil }
        return MacApprovalLinkScope(
            mac: SendPairing(id: mac.id, generation: pairingGeneration, bridgeGeneration: nil),
            bridge: SendPairing(id: bridge.id, generation: pairingGeneration, bridgeGeneration: bridgeSendGeneration),
            macEndpoints: mac.automaticEndpoints, bridgeEndpoints: bridge.automaticEndpoints
        )
    }

    var canEnableMacApprovalLink: Bool { macApprovalLinkScope?.bridgeOrigin != nil }
    var macApprovalLinkBusy: Bool { macApprovalLinkOperation?.scope == macApprovalLinkScope && macApprovalLinkOperation != nil }
    var macApprovalLinkStatus: MacApprovalLink.Status {
        macApprovalLinkResult?.scope == macApprovalLinkScope ? macApprovalLinkResult?.status ?? .unchecked : .unchecked
    }
    var macApprovalLinkError: String? {
        macApprovalLinkResult?.scope == macApprovalLinkScope ? macApprovalLinkResult?.error : nil
    }

    func refreshMacApprovalLink() async { await updateMacApprovalLink(enabled: nil) }
    func setMacApprovalLink(enabled: Bool) async { await updateMacApprovalLink(enabled: enabled) }

    private func isCurrentMacApprovalLink(_ scope: MacApprovalLinkScope) -> Bool {
        !Task.isCancelled && macApprovalLinkScope == scope && holdsSendPairing(scope.mac) && holdsSendPairing(scope.bridge)
    }

    private func macApprovalLinkClients(_ scope: MacApprovalLinkScope) async -> (CompanionClient?, CompanionClient?) {
        guard isCurrentMacApprovalLink(scope), let mac = connection, let bridge = mac.bridgeConnection else { return (nil, nil) }
        let macClient = token.map { CompanionClient(connection: mac, token: $0) }
        let bridgeClient = bridgeToken.map { CompanionClient(connection: bridge, token: $0) }
        async let macRoute = macClient?.routeForMacApprovalLink()
        async let bridgeRoute = bridgeClient?.routeForMacApprovalLink(at: scope.secureBridgeEndpoint)
        let routes = await (macRoute, bridgeRoute)
        return isCurrentMacApprovalLink(scope) ? routes : (nil, nil)
    }

    private func macApprovalLinkEndpoint(_ client: CompanionClient?, scope: MacApprovalLinkScope) -> MacApprovalLink.Endpoint? {
        guard let client else { return nil }
        return { [weak self] change in
            guard await self?.isCurrentMacApprovalLink(scope) == true else { throw CancellationError() }
            let reply = try await client.macApprovalLink(change)
            guard await self?.isCurrentMacApprovalLink(scope) == true else { throw CancellationError() }
            return reply
        }
    }

    private func updateMacApprovalLink(enabled: Bool?) async {
        guard !Task.isCancelled, let scope = macApprovalLinkScope,
              macApprovalLinkOperation?.scope != scope else { return }
        let operation = MacApprovalLinkOperation(scope: scope)
        macApprovalLinkOperation = operation
        defer { if macApprovalLinkOperation == operation { macApprovalLinkOperation = nil } }
        macApprovalLinkResult = MacApprovalLinkResult(scope: scope, status: .unchecked)
        while macApprovalLinkTokenRefresh == scope {
            try? await Task.sleep(for: .milliseconds(50))
            guard isCurrentMacApprovalLink(scope) else { return }
        }

        let (mac, bridge) = await macApprovalLinkClients(scope)
        guard isCurrentMacApprovalLink(scope) else { return }
        // Disabling does not depend on either endpoint probe succeeding.
        let macDeviceID: String?
        if enabled == false { macDeviceID = nil }
        else { macDeviceID = try? await mac?.liveActivityApprovalPairingId(timeout: 3) }
        guard isCurrentMacApprovalLink(scope) else { return }
        let hosts = MacApprovalLink.Hosts(
            mac: macApprovalLinkEndpoint(mac, scope: scope), bridge: macApprovalLinkEndpoint(bridge, scope: scope),
            bridgeOrigin: scope.bridgeOrigin, macDeviceID: macDeviceID
        )
        do {
            let status: MacApprovalLink.Status
            switch enabled {
            case .some(true):
                guard let mac, let bridge, scope.bridgeOrigin != nil else { throw MacApprovalLink.Failure.unavailable }
                status = try await MacApprovalLink.enable(hosts, registerTokens: {
                    try await self.postMacApprovalLinkTokens(to: mac, bridge: bridge, scope: scope, during: operation)
                }, isCurrent: { self.isCurrentMacApprovalLink(scope) })
            case .some(false):
                macApprovalLinkTokenReceipt = nil
                revokeInactiveMacArtwork()
                status = try await MacApprovalLink.disable(hosts, isCurrent: { self.isCurrentMacApprovalLink(scope) })
            case .none:
                status = try await MacApprovalLink.read(hosts, isCurrent: { self.isCurrentMacApprovalLink(scope) })
            }
            guard isCurrentMacApprovalLink(scope) else { return }
            macApprovalLinkResult = MacApprovalLinkResult(scope: scope, status: status)
            if status == .enabled {
                await refreshMacApprovalLinkTokensIfEnabled(during: operation)
            } else if enabled != true {
                await reconcileNativeApprovalsAfterLinkChange(scope)
            }
        } catch is CancellationError {
            if isCurrentMacApprovalLink(scope) {
                macApprovalLinkResult = MacApprovalLinkResult(scope: scope, status: .unchecked)
            }
        } catch {
            guard isCurrentMacApprovalLink(scope) else { return }
            let needsToken = error as? MacApprovalLink.Failure == .missingNotificationToken
            if needsToken { registerForRemoteNotificationsIfAllowed() }
            let status = (try? await MacApprovalLink.read(hosts, isCurrent: { self.isCurrentMacApprovalLink(scope) })) ?? .unavailable
            guard isCurrentMacApprovalLink(scope) else { return }
            let message = needsToken
                ? "Allow notifications on this iPhone, then try again once its push token is ready."
                : "Couldn’t confirm the change on both computers.\u{00A0} You can retry setup or turn it off."
            macApprovalLinkResult = MacApprovalLinkResult(scope: scope, status: status, error: message)
        }
    }

    private func reconcileNativeApprovalsAfterLinkChange(_ scope: MacApprovalLinkScope) async {
        guard let route = transcriptRoute, route.authority.pairing == scope.mac,
              state.bots.contains(where: { !state.pendingNativeApprovalIDs(forThread: $0.threadId).isEmpty })
        else { return }
        for _ in 0..<2 {
            guard isCurrentMacApprovalLink(scope), isCurrentTranscriptRoute(route),
                  case .newerState? = try? await hydrateSnapshot() else { return }
        }
    }

    private var macApprovalLinkTokens: MacApprovalLinkTokens {
        MacApprovalLinkTokens(alert: devicePushToken, start: pushToStartRegistration.latestToken)
    }

    private func postMacApprovalLinkTokens(
        to mac: CompanionClient, bridge: CompanionClient, scope: MacApprovalLinkScope, during operation: MacApprovalLinkOperation?
    ) async throws -> MacApprovalLink.TokenKind {
        // If APNs rotates during the operation, finish posting that version
        // before posting its replacement and asking the Mac for its proof.
        for _ in 0..<3 {
            guard isCurrentMacApprovalLink(scope), macApprovalLinkOperation == operation else { throw CancellationError() }
            let tokens = macApprovalLinkTokens
            guard let kind = tokens.kind else { throw MacApprovalLink.Failure.missingNotificationToken }
            async let macResult: Void = postMacApprovalLinkTokens(tokens, to: mac, scope: scope, during: operation)
            async let bridgeResult: Void = postMacApprovalLinkTokens(tokens, to: bridge, scope: scope, during: operation)
            _ = try await (macResult, bridgeResult)
            guard isCurrentMacApprovalLink(scope), macApprovalLinkOperation == operation else { throw CancellationError() }
            if tokens == macApprovalLinkTokens {
                macApprovalLinkTokenReceipt = (scope, tokens)
                return kind
            }
        }
        throw MacApprovalLink.Failure.unavailable
    }

    private func postMacApprovalLinkTokens(
        _ tokens: MacApprovalLinkTokens, to client: CompanionClient, scope: MacApprovalLinkScope,
        during operation: MacApprovalLinkOperation?
    ) async throws {
        if let alert = tokens.alert {
            guard isCurrentMacApprovalLink(scope), macApprovalLinkOperation == operation else { throw CancellationError() }
            try await client.registerPushToken(alert)
        }
        if let start = tokens.start {
            guard isCurrentMacApprovalLink(scope), macApprovalLinkOperation == operation else { throw CancellationError() }
            try await client.registerLiveActivityToken(start, kind: .pushToStart)
        }
    }

    private func refreshMacApprovalLinkTokensIfEnabled(during operation: MacApprovalLinkOperation? = nil) async {
        guard let scope = macApprovalLinkScope, macApprovalLinkStatus == .enabled,
              macApprovalLinkOperation == operation, macApprovalLinkTokenRefresh != scope,
              macApprovalLinkTokens.kind != nil else { return }
        if let receipt = macApprovalLinkTokenReceipt, receipt.scope == scope, receipt.tokens == macApprovalLinkTokens { return }
        macApprovalLinkTokenRefresh = scope
        defer { if macApprovalLinkTokenRefresh == scope { macApprovalLinkTokenRefresh = nil } }
        let (mac, bridge) = await macApprovalLinkClients(scope)
        guard let mac, let bridge, isCurrentMacApprovalLink(scope), macApprovalLinkOperation == operation,
              macApprovalLinkStatus == .enabled else { return }
        _ = try? await postMacApprovalLinkTokens(to: mac, bridge: bridge, scope: scope, during: operation)
    }

    private func rememberRejectedDraft(_ draft: RejectedSendDraft?, in origin: SendDestination) {
        guard let draft, holdsSendPairing(origin.pairing) else { return }
        rejectedSendDrafts[origin, default: []].append(draft)
    }

    private func withOriginSendState(_ pairing: SendPairing, _ update: (inout CompanionState) -> Void) {
        guard holdsSendPairing(pairing) else { return }
        if client?.connection.id == pairing.id {
            update(&state)
        } else {
            hostStateCache.updateParkedState(pairingID: pairing.id, update)
        }
    }

    /// Returns an affirmative cancellation of the exact observed row.
    @discardableResult
    func cancelQueued(_ item: QueuedSend, in target: TranscriptTarget, restoringDraft: Bool = false) async -> Bool {
        guard let client, isCurrentTranscript(target), item.queued,
              state.pendingQueued[target.threadID]?.contains(item) == true else { return false }
        let origin = SendDestination(target)
        let cancellation = QueueCancellation(origin: origin, queueID: item.queueId)
        guard queueCancellations.insert(cancellation).inserted else { return false }
        defer { queueCancellations.remove(cancellation) }

        func removeOwnedRow(restore: Bool) -> Bool {
            var removed = false
            withOriginSendState(origin.pairing) { state in
                guard state.pendingQueued[origin.threadID]?.contains(item) == true else { return }
                state.cancelPendingQueued(threadId: origin.threadID, queueId: item.queueId)
                removed = true
            }
            if removed, restore {
                let draft = RejectedSendDraft(
                    id: item.queueId,
                    text: item.rawText ?? item.text,
                    attachments: item.rawText == nil ? [] : item.attachments,
                    recording: nil
                )
                rememberRejectedDraft(draft, in: origin)
            }
            return removed
        }

        // Room queue rows are local, while bot queue rows need a host receipt.
        guard case let .bot(botID) = target.owner else { return removeOwnedRow(restore: restoringDraft) }
        do {
            try await client.cancelQueued(botId: botID, queueId: item.queueId)
            return removeOwnedRow(restore: restoringDraft)
        } catch let error as APIError where error.isUnauthorized {
            if isCurrentTranscriptRoute(target.route) { status = .unauthorized }
        } catch let error as APIError where error.isNotFound {
            let message = error.errorDescription ?? ""
            if message == "no such queued message" || message == "no such bot" {
                _ = removeOwnedRow(restore: false)
            } else if isCurrentTranscriptRoute(target.route), message.contains("no route") {
                // Packaged companion older than #224 deny-lists DELETE /queue/.
                // Dropping the chip locally would hide a message that still sends.
                actionError = "This Mac is running an older BotFleet.\u{00A0} Update BotFleet on your computer, then you can cancel a queued message."
            } else if isCurrentTranscriptRoute(target.route) {
                recordActionError(error)
            }
        } catch {
            if isCurrentTranscriptRoute(target.route) { recordActionError(error) }
        }
        return false
    }

    typealias QuestionAnswerTarget = PendingQuestionDraftStore<SendPairing>.Key

    private var questionDraftPairing: SendPairing? {
#if DEBUG
        // The simulated question has no client. Allow a local draft without
        // creating any transport or granting an export or submission route.
        if client == nil, let connection,
           ProcessInfo.processInfo.arguments.contains("-store-preview"),
           ProcessInfo.processInfo.arguments.contains("-chat-fixture-question") {
            return SendPairing(id: connection.id, generation: pairingGeneration, bridgeGeneration: nil)
        }
#endif
        guard let route = transcriptRoute, transcriptExportRosterAuthority == route.authority else { return nil }
        return route.authority.pairing
    }

    func questionAnswerTarget(for chat: Chat, message: Message) -> QuestionAnswerTarget? {
        guard let pairing = questionDraftPairing,
              let question = PendingQuestionAnswer(
                pairingID: pairing.id, threadID: chat.threadId, message: message
              ) else { return nil }
        return QuestionAnswerTarget(scope: pairing, question: question)
    }

    func questionDraft(for target: QuestionAnswerTarget) -> PendingQuestionAnswer.Draft {
        questionDrafts.draft(for: target)
    }

    func setQuestionDraft(_ text: String, for target: QuestionAnswerTarget) {
        guard holdsSendPairing(target.scope), questionDraftPairing == target.scope,
              target.scope.id.utf8.elementsEqual(target.question.pairingID) else { return }
        questionDrafts.setText(text, for: target)
    }

    func answerQuestion(_ choice: String, chat: Chat, target: QuestionAnswerTarget, routeGeneration: Int) async {
        guard chatRouteGeneration == routeGeneration, let route = transcriptRoute,
              route.authority.pairing == target.scope,
              let client, client.connection.id.utf8.elementsEqual(target.question.pairingID),
              target.question.threadID.elementsEqual(chat.threadId.utf8),
              !choice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        func currentPendingQuestion() -> Bool {
            guard chatRouteGeneration == routeGeneration, isCurrentTranscriptRoute(route),
                  transcriptExportRosterAuthority == route.authority,
                  !questionDrafts.hasConflict(for: target) else { return false }
            let leaf: String?
            switch chat {
            case .bot(let displayed):
                guard let bot = state.bots.first(where: { $0.id.utf8.elementsEqual(displayed.id.utf8) }),
                      bot.threadId.utf8.elementsEqual(target.question.threadID),
                      state.viewingThreadId(forBotId: bot.id) == nil,
                      bot.tasks?.contains(where: {
                          $0.threadId.utf8.elementsEqual(target.question.threadID) && $0.archivedAt != nil
                      }) != true else { return false }
                leaf = bot.activeLeafId
            case .room(let displayed):
                guard state.rooms.contains(where: {
                    $0.id.utf8.elementsEqual(displayed.id.utf8) && $0.threadId.utf8.elementsEqual(target.question.threadID)
                }) else { return false }
                leaf = nil
            }
            guard let messages = state.confirmedVisibleTranscript(forThread: chat.threadId, activeLeafId: leaf) else { return false }
            return target.question.isPending(in: messages)
        }

        guard questionDrafts.begin(for: target) else { return }
        var outcome: PendingQuestionAnswer.Draft.Phase = .unverified
        defer { questionDrafts.finish(outcome, for: target) }
        guard status == .live else { return }

        do {
            outcome = try await client.answerPendingQuestion(target.question, choice: choice) {
                self.status == .live && currentPendingQuestion()
            }
        } catch let error as APIError where error.isUnauthorized {
            if isCurrentTranscriptRoute(route) { status = .unauthorized }
        } catch {
            // A read or write failed. Keep the answer for a manual retry.
            outcome = .unconfirmed
        }
    }

    func answer(chat: Chat, card: OptionCard, choice: String) async {
        guard card.isPending, let requestId = card.requestId,
              !card.isPermission || card.options.contains(where: { $0.utf8.elementsEqual(choice.utf8) }) else { return }
        await answer(
            threadId: chat.threadId,
            requestId: requestId,
            choice: choice,
            isPermission: card.isPermission
        )
    }

    /// What this computer can do for a voice call: which providers hold a
    /// key and which one a call would take.  Booleans and a choice, never a
    /// key -- the permanent credentials stay on the computer.  Throws so a
    /// voice call can tell "unreachable" from "no provider" and say so.
    func voiceCallStatus() async throws -> StsStatus {
        guard let client else { throw APIError.transport("Not connected to your computer.") }
        return try await client.stsStatus()
    }

    /// One short-lived call token.  Spent opening a single realtime session;
    /// it is not the provider's permanent key and it is not a credential for
    /// anything else.
    func voiceCallToken(provider: String) async throws -> StsSessionToken {
        guard let client else { throw APIError.transport("Not connected to your computer.") }
        return try await client.stsToken(provider: provider)
    }

    /// Allow every permission request waiting in this conversation (the
    /// desktop's "Approve All").  The cards settle through the stream as the
    /// harness answers each one, so nothing is folded in here.
    @discardableResult
    func approveAll(chat: Chat) async -> Bool {
        let threadId = chat.threadId
        return await perform { _ = try await $0.approveAll(threadId: threadId) }
    }

    /// Answer an in-app card or a notification action that has its IDs.
    ///
    /// `quietly` is for the callers with no screen to show a banner on.  A
    /// lock-screen Approve or Deny that fails is reported by its own
    /// follow-up notification, and writing `actionError` as well would raise
    /// the app-wide "Something went wrong" modal the next time the app is
    /// opened — over, and in place of, whatever message the user may have
    /// been reading. Use the existing banner behavior for in-app cards.
    @discardableResult
    func answer(
        threadId: String,
        requestId: String,
        choice: String,
        isPermission: Bool,
        quietly: Bool = false,
        verifiesDelivery: Bool = false
    ) async -> Bool {
        let route = verifiesDelivery ? transcriptRoute : nil
        guard !verifiesDelivery || route != nil else { return false }
        guard let behavior = OptionCard.responseBehavior(for: choice, isPermission: isPermission) else {
            if !quietly { actionError = "This permission choice isn’t supported by BotFleet." }
            return false
        }
        return await perform(quietly: quietly, from: route) {
            try await $0.respond(
                threadId: threadId, requestId: requestId, behavior: behavior,
                message: behavior == "answer" ? choice : nil, verifiesDelivery: verifiesDelivery
            )
        }
    }

    private var liveActivityApprovalAttempts = LiveActivityApprovalAttempts()

    /// Local cards name the saved pairing slot. Remote cards name the
    /// server-issued device ID returned by that pairing's authenticated route.
    var liveActivityApprovalStamp: String? {
        client.map { LiveActivityApprovalTarget.localPairingID($0.connection.id) }
    }

    private struct LiveActivityPairedClient: Sendable {
        let client: CompanionClient
        let pairing: SendPairing
    }

    private enum LiveActivityPairingProbe: Sendable {
        case match(LiveActivityPairedClient)
        case unauthorized(SendPairing)
        case unavailable
    }

    private var inactiveMacArtworkRevision = 0

    private static func samePairingID(_ first: String?, _ second: String?) -> Bool {
        first.map { Data($0.utf8) } == second.map { Data($0.utf8) }
    }

    private func revokeInactiveMacArtwork() {
        inactiveMacArtworkRevision &+= 1
        LiveActivityAvatarCache.pushedMacFiles?.revoke()
    }

    private func revokeInactiveMacArtwork(for pairing: SendPairing) {
        guard holdsSendPairing(pairing), pairing.bridgeGeneration == nil,
              let connection, connection.supportsMacControls, Self.samePairingID(connection.id, pairing.id) else { return }
        revokeInactiveMacArtwork()
    }

    var canPrepareInactiveMacArtwork: Bool {
        guard let mac = connection, mac.supportsMacControls, let server = mac.bridgeConnection,
              server.isServerPairing, !Self.samePairingID(mac.id, server.id) else { return false }
        return Self.samePairingID(server.id, client?.connection.id)
    }

    private func liveActivityClient(
        for target: LiveActivityApprovalTarget, observingArtworkRevocation: Bool = false
    ) async throws -> LiveActivityPairedClient? {
        while !launchRestoreSettled || restorePending {
            scheduleLaunchRestore(yieldsFirst: false)
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        guard let primary = connection else { return nil }
        let primaryGeneration = pairingGeneration
        let secondaryGeneration = bridgeSendGeneration
        let stored = [primary] + [primary.bridgeConnection].compactMap { $0 }
        var candidates: [LiveActivityPairedClient] = []
        for saved in stored {
            if target.isLocal, !target.matchesPairing(savedConnectionID: saved.id) { continue }
            let isBridgeSlot = saved.id == primary.bridgeConnection?.id
            let pairing = SendPairing(
                id: saved.id, generation: primaryGeneration, bridgeGeneration: isBridgeSlot ? secondaryGeneration : nil
            )
            guard holdsSendPairing(pairing) else { continue }
            if let client, client.connection.id == saved.id {
                candidates.append(LiveActivityPairedClient(client: client, pairing: pairing))
                continue
            }
            let remembered = isBridgeSlot ? bridgeToken : token
            let credential: String
            if let remembered {
                credential = remembered
            } else {
                let id = saved.id
                let restored = await Task.detached(priority: .userInitiated) { Self.readLaunchToken(id) }.value
                guard case .token(let value) = restored, holdsSendPairing(pairing) else { continue }
                credential = value
            }
            candidates.append(LiveActivityPairedClient(
                client: CompanionClient(connection: saved, token: credential), pairing: pairing
            ))
        }
        if target.isLocal, candidates.count != 1 { return nil }
        // Keep duplicate detection across pairings, while trying only the
        // authorized transport routes belonging to each pairing.
        return await withTaskGroup(of: LiveActivityPairingProbe.self) { group in
            for candidate in candidates {
                group.addTask {
                    do {
                        let route: CompanionClient?
                        if observingArtworkRevocation {
                            route = try await candidate.client.routeForPushedApprovalArtwork(target)
                        } else {
                            route = await candidate.client.routeForBackgroundApproval(target)
                        }
                        guard let route else { return .unavailable }
                        return .match(LiveActivityPairedClient(client: route, pairing: candidate.pairing))
                    } catch let error as APIError where error.isUnauthorized {
                        return .unauthorized(candidate.pairing)
                    } catch {
                        return .unavailable
                    }
                }
            }
            var matches: [LiveActivityPairedClient] = []
            for await result in group {
                switch result {
                case .match(let route): matches.append(route)
                case .unauthorized(let pairing): revokeInactiveMacArtwork(for: pairing)
                case .unavailable: break
                }
            }
            return matches.count == 1 ? matches.first : nil
        }
    }

    /// A push-to-start wake may have no scene or event stream. Read the
    /// authenticated host's profile and card without changing the selected
    /// host, navigating, registering a token or sending a decision.
    func withPushedActivityStill(
        for target: LiveActivityApprovalTarget,
        inactiveMacKey: PushedActivityAvatarKey?,
        allowsSelected: Bool,
        apply: @MainActor (LiveActivityAvatarLoader.PushedStill, String, LiveActivityAvatarPlacement) async -> Bool
    ) async throws -> Bool {
        let revision = inactiveMacArtworkRevision
        let initialScope = transcriptRoute
        guard !target.isLocal, let route = try await liveActivityClient(for: target, observingArtworkRevocation: true),
              let scope = transcriptRoute,
              initialScope.map(isCurrentTranscriptRoute) != false,
              let placement = LiveActivityAvatarPlacement.resolve(
                  origin: route.pairing.id, selected: scope.authority.pairing.id,
                  mac: canPrepareInactiveMacArtwork ? connection?.id : nil,
                  server: canPrepareInactiveMacArtwork ? connection?.bridgeConnection?.id : nil
              ), allowsSelected || placement == .inactiveMac
        else { return false }
        func stillPaired() -> Bool {
            guard holdsSendPairing(route.pairing), isCurrentTranscriptRoute(scope) else { return false }
            switch placement {
            case .selected: return status != .unauthorized
            case .inactiveMac:
                return revision == inactiveMacArtworkRevision && canPrepareInactiveMacArtwork
                    && inactiveMacKey?.isFresh(at: Date()) == true
            }
        }
        guard stillPaired() else { return false }
        do {
            async let fleet = route.client.fleet(messages: 0)
            async let page = route.client.messages(threadId: target.threadID, limit: 200)
            let (snapshot, transcript) = try await (fleet, page)
            guard stillPaired(),
                  let bot = target.pushedAvatarBot(fleet: snapshot, messages: transcript.messages),
                  let still = try await LiveActivityAvatarLoader.pushedStill(for: bot, session: self, client: route.client, placement: placement),
                  stillPaired() else { return false }
            if placement == .inactiveMac {
                async let currentFleet = route.client.fleet(messages: 0)
                async let currentPage = route.client.messages(threadId: target.threadID, limit: 200)
                let (latest, messages) = try await (currentFleet, currentPage)
                guard stillPaired(), let current = target.pushedAvatarBot(fleet: latest, messages: messages.messages),
                      current.avatarCrop == bot.avatarCrop,
                      current.avatarUrl.map({ Data($0.utf8) }) == bot.avatarUrl.map({ Data($0.utf8) }),
                      current.color.utf8.elementsEqual(bot.color.utf8) else { return false }
            }
            return await apply(still, route.pairing.id, placement)
        } catch let error as APIError where error.isUnauthorized {
            revokeInactiveMacArtwork(for: route.pairing)
            return false
        }
    }

    /// Cold launches can answer directly from the saved pairing without a scene
    /// or an event stream. A failed or duplicate tap leaves the card visible.
    func answerFromLiveActivity(_ target: LiveActivityApprovalTarget) async -> Bool {
        await performBackgroundApproval(target, timeout: Self.liveActivityActionTimeoutNanoseconds) == .newData
    }

    private func performBackgroundApproval(
        _ target: LiveActivityApprovalTarget, timeout: UInt64
    ) async -> BackgroundRefreshOutcome {
        let attempt: @MainActor @Sendable () async throws -> Bool = {
            guard let route = try await self.liveActivityClient(for: target) else { return false }
            try Task.checkCancellation()
            guard self.holdsSendPairing(route.pairing),
                  self.liveActivityApprovalAttempts.begin(target, pairedConnectionID: route.pairing.id) else { return false }
            var confirmed = false
            defer {
                self.liveActivityApprovalAttempts.finish(target, pairedConnectionID: route.pairing.id, confirmed: confirmed)
            }
            async let fleet = route.client.fleet(messages: 0)
            async let page = route.client.messages(threadId: target.threadID, limit: 200)
            let (snapshot, transcript) = try await (fleet, page)
            try Task.checkCancellation()
            guard self.holdsSendPairing(route.pairing),
                  let answer = target.answer(fleet: snapshot, messages: transcript.messages) else { return false }
            confirmed = try await route.client.respondToLiveActivity(target, answer: answer)
            return confirmed && self.holdsSendPairing(route.pairing)
        }
        return await BackgroundRefreshCoordinator.run(timeoutNanoseconds: timeout) { try await attempt() }
    }

    /// A bare notification-action background launch gets a much smaller
    /// execution budget than the 15 s full background-fetch grant in
    /// `CompanionAppDelegate` — long enough for one hydrate-and-respond
    /// round trip, plus rebuilding the client first on a cold launch, short
    /// enough to stay well inside what iOS is likely to allow before
    /// reclaiming the process.
    private static let approvalActionTimeoutNanoseconds: UInt64 = 8_000_000_000

    /// A Live Activity intent is not a notification action.  Nothing is
    /// holding a completion handler that has to be released, and the system
    /// keeps the app alive for its own background window, so this gets the
    /// longer budget — still bounded, because a process left waiting on a
    /// harness that never answers is reclaimed either way.
    private static let liveActivityActionTimeoutNanoseconds: UInt64 = 20_000_000_000

    /// What answering a notification action actually accomplished.  The
    /// banner is gone the instant the user taps an action, so this is the
    /// only way a follow-up notification knows what to say.
    enum ApprovalActionOutcome: Equatable {
        case delivered
        case needsAppOpened
        case failed
    }

    /// Resolve a fallback alert with the same exact, bounded route as a
    /// Live Activity. This path can send an answer without changing the
    /// selected host, current chat, or in-memory transcript.
    @discardableResult
    func answerPendingRequest(target: NotificationTarget, approve: Bool) async -> ApprovalActionOutcome {
        let bounded: BackgroundRefreshOutcome
        if let addressed = target.approvalTarget(approve: approve) {
            bounded = await performBackgroundApproval(addressed, timeout: Self.approvalActionTimeoutNanoseconds)
        } else {
            bounded = .noData
        }

        let outcome: ApprovalActionOutcome
        switch bounded {
        case .newData: outcome = .delivered
        case .noData: outcome = .needsAppOpened
        case .failed: outcome = .failed
        }

        switch outcome {
        case .delivered:
            break
        case .needsAppOpened:
            NotificationCoordinator.shared.deliverFollowUp(
                title: "Open BotFleet to Answer",
                body: "Open the app to answer this request.",
                target: target
            )
        case .failed:
            NotificationCoordinator.shared.deliverFollowUp(
                title: "Couldn't Deliver That Answer",
                body: "Open BotFleet to try again.",
                target: target
            )
        }
        return outcome
    }

    /// Reply on a question notification, from a `UNTextInputNotificationAction`.
    ///
    /// The reply uses the question's free-text route and carries the typed
    /// body through unchanged.
    @discardableResult
    func replyToPendingRequest(target: NotificationTarget, message: String) async -> ApprovalActionOutcome {
        let bounded: BackgroundRefreshOutcome
        if let addressed = LiveActivityApprovalTarget(question: target, reply: message) {
            bounded = await performBackgroundApproval(addressed, timeout: Self.approvalActionTimeoutNanoseconds)
        } else {
            bounded = .noData
        }

        let outcome: ApprovalActionOutcome
        switch bounded {
        case .newData: outcome = .delivered
        case .noData: outcome = .needsAppOpened
        case .failed: outcome = .failed
        }

        switch outcome {
        case .delivered:
            break
        case .needsAppOpened:
            NotificationCoordinator.shared.deliverFollowUp(
                title: "Open BotFleet to Reply",
                body: "Open the app to send that reply.",
                target: target
            )
        case .failed:
            NotificationCoordinator.shared.deliverFollowUp(
                title: "Couldn't Deliver That Reply",
                body: "Open BotFleet to try again.",
                target: target
            )
        }
        return outcome
    }

    /// Refresh the APNs sender health cached for the Settings row.
    ///
    /// A 404 is the explicit success case for this method: it means the
    /// sidecar is older than PR #383 and does not report the route, which
    /// the row renders as `PushSenderHealthView.notReported`.  All other
    /// failures keep the previous cached value (Settings is informational,
    /// not an action), so a transient network blip never blanks the row.
    @discardableResult
    func refreshPushSenderHealth() async -> Bool {
        guard let client else { return false }
        do {
            let health = try await client.pushSenderHealth()
            pushSenderHealth = health
            pushSenderHealthNotReported = false
            return true
        } catch let error as APIError where error.isNotFound {
            pushSenderHealth = nil
            pushSenderHealthNotReported = true
            return false
        } catch {
            return false
        }
    }

    /// Make a new bot. The harness chooses its name, colour and greeting, so
    /// one made here is indistinguishable from one made on the desktop.
    ///
    /// Creating a bot does not broadcast — the desktop adds it optimistically
    /// too — so the new bot is folded in here rather than waited for. Return
    /// it so the caller can open it, which is the only reason anyone taps the
    /// button.
    @discardableResult
    func createBot() async -> Bot? {
        guard let client else { return nil }
        do {
            let bot = try await client.createBot()
            state.apply(.bot(bot))
            return bot
        } catch {
            recordActionError(error)
            return nil
        }
    }

    /// Duplicate a bot: make a new one, then copy onto it the profile fields a
    /// paired phone is allowed to set (`BotDuplicate.profilePatch`).  The new
    /// bot is folded in as soon as it exists, so if filling in its profile
    /// fails the person still sees the bot that was made, with the reason.
    @discardableResult
    func duplicateBot(_ source: Bot) async -> Bot? {
        guard let client else { return nil }
        let patch = BotDuplicate.profilePatch(from: source)
        let created: Bot
        do {
            created = try await client.createBot()
            state.apply(.bot(created))
        } catch {
            recordActionError(error)
            return nil
        }
        do {
            let patched = try await client.updateProfile(botId: created.id, patch: patch)
            state.apply(.bot(patched))
            return patched
        } catch {
            if !isCancellation(error) {
                actionError = "The new bot was made, but its profile could not be copied.\u{00A0} \(error.localizedDescription)"
            }
            return created
        }
    }

    /// Make a room from the phone. Same shape as `createBot`: fold it in
    /// rather than wait for a broadcast, and hand it back so it can be opened.
    @discardableResult
    func createRoom(
        name: String?,
        memberIds: [String],
        cwd: String? = nil,
        bulletin: String? = nil,
        defaultResponder: GroupResponder? = nil
    ) async -> Room? {
        guard let client else { return nil }
        do {
            let room = try await client.createRoom(
                name: name,
                memberIds: memberIds,
                cwd: cwd,
                bulletin: bulletin,
                defaultResponder: defaultResponder
            )
            state.apply(.room(room))
            return room
        } catch {
            recordActionError(error)
            return nil
        }
    }

    func interrupt(bot: Bot) async {
        await interrupt(bot: bot, threadId: bot.threadId)
    }

    /// Stop the turn admitted on one of the bot's conversations, which is
    /// not always the bot's main thread: a send into a viewed conversation
    /// starts its turn under that conversation, and Stop must address it
    /// there or the broker answers that no turn is active.
    func interrupt(bot: Bot, threadId: String) async {
        guard let client else { return }
        do {
            try await client.interrupt(botId: bot.id, threadId: threadId)
        } catch let error as APIError where error.isUnauthorized {
            status = .unauthorized
        } catch let error as APIError where error.isConflict {
            await refreshAfterTaskConflict()
            recordActionError(error)
        } catch {
            recordActionError(error)
        }
    }

    func interrupt(room: Room) async {
        guard let client else { return }
        do {
            try await client.interrupt(groupId: room.id, threadId: room.threadId)
        } catch let error as APIError where error.isUnauthorized {
            status = .unauthorized
        } catch let error as APIError where error.isConflict {
            await refreshAfterTaskConflict()
            recordActionError(error)
        } catch {
            recordActionError(error)
        }
    }

    func compactBot(_ bot: Bot) async {
        guard let client else { return }
        do {
            try await client.compactBot(botId: bot.id)
        } catch let error as APIError where error.isUnauthorized {
            status = .unauthorized
        } catch {
            recordActionError(error)
        }
    }

    func clearBotCompaction(_ bot: Bot) async {
        guard let client else { return }
        do {
            try await client.clearBotCompaction(botId: bot.id)
        } catch let error as APIError where error.isUnauthorized {
            status = .unauthorized
        } catch {
            recordActionError(error)
        }
    }

    /// APNs background delivery refreshes the current snapshot without
    /// selecting a chat.  The delegate awaits this before reporting fetch
    /// completion, and `connect` keeps the event stream ready during the
    /// remaining background execution window.
    func refreshFromRemoteNotification() async throws -> Bool {
        if client == nil, restorePending || !launchRestoreSettled {
            connect()
            // The delegate's background budget is 15 seconds.  Leave the rest
            // of it for the hydrate after the keychain read returns.
            let deadline = Date().addingTimeInterval(8)
            while client == nil, !Task.isCancelled, Date() < deadline,
                  !launchRestoreSettled || launchRestoreTask != nil {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        guard let client else { return false }
        connect()
        switch try await hydrateSnapshot(using: client) {
        case let .applied(changed): return changed
        case .newerState: return true
        case .pairingChanged: return false
        }
    }

    /// Wait for the current app-open to settle before local-only Live
    /// Activities are allowed to reappear, without issuing a second
    /// full-fleet fetch of our own on top of the one `connect()` may
    /// already be doing.
    ///
    /// `run()`'s hello handling already resumes the SSE cursor and, only
    /// when the hello frame reports `resumed: false`, performs the one cold
    /// hydration the app needs.  This used to call `hydrateSnapshot` here
    /// too, unconditionally — a second full-fleet download on every
    /// foreground even when the resume needed none at all (IO13).  So this
    /// now just waits for `connect()`'s own stream to reach `.live`, which
    /// covers both cases: a resumed stream needed no hydrate, and a cold
    /// one already got its hydrate from `run()` before flipping to `.live`.
    /// Only a stream that cannot settle within the deadline — resume not
    /// possible, or no route to the Mac yet — falls back to one direct
    /// hydrate here, so Live Activities still get *something*.
    func refreshLiveActivityState() async -> CompanionState? {
        var clientWaitBackoff = LiveActivityRefreshBackoff()
        while client == nil, !Task.isCancelled {
            if restorePending || !launchRestoreSettled { connect() }
            guard client == nil else { break }
            let delay = clientWaitBackoff.takeNextDelay()
            try? await Task.sleep(nanoseconds: delay)
        }
        guard !Task.isCancelled, client != nil else { return nil }

        connect()
        let deadline = Date().addingTimeInterval(10)
        while !Task.isCancelled, Date() < deadline {
            switch status {
            case .live:
                return state
            case .unauthorized:
                return nil
            case .unpaired, .connecting, .offline, .macOffline:
                break
            }
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        guard !Task.isCancelled else { return nil }

        // The stream did not settle in time — fall back to one direct
        // hydrate, with the same bounded retry the direct fetch always had.
        var retryBackoff = LiveActivityRefreshBackoff()
        while !Task.isCancelled {
            guard let requestClient = client else { return nil }
            do {
                switch try await hydrateSnapshot(using: requestClient) {
                case .applied:
                    return state
                case .newerState:
                    let delay = retryBackoff.takeNextDelay()
                    try? await Task.sleep(nanoseconds: delay)
                    continue
                case .pairingChanged:
                    continue
                }
            } catch is CancellationError {
                return nil
            } catch let error as APIError where error.isUnauthorized {
                status = .unauthorized
                return nil
            } catch {
                let delay = retryBackoff.takeNextDelay()
                try? await Task.sleep(nanoseconds: delay)
            }
        }
        return nil
    }

    private func refreshAfterTaskConflict() async {
        do {
            _ = try await hydrateSnapshot()
        } catch {
            restartStream()
            connect()
        }
    }

    /// Ask for one fresh cloud viewer URL. Unlike ordinary actions this
    /// returns the value to a browser sheet and never writes it to app state.
    func cloudDesktop(for bot: Bot) async throws -> URL {
        guard supportsMacHostControls else { throw APIError.transport("Live cloud desktops require a Mac pairing.") }
        guard let client, let route = transcriptRoute else { throw APIError.transport("This computer is offline.") }
        do {
            let url = try await client.cloudDesktop(botId: bot.id).url
            guard isCurrentTranscriptRoute(route) else { throw CancellationError() }
            return url
        } catch let error as APIError where error.isUnauthorized {
            if isCurrentTranscriptRoute(route) { status = .unauthorized }
            throw error
        }
    }

    /// Ask the paired Mac to open or unhide the BotFleet desktop app.
    func openDesktopApp() async throws {
        guard supportsMacHostControls else { throw APIError.transport("Open BotFleet on your Mac from a Mac pairing.") }
        guard let client, let route = transcriptRoute else { throw APIError.transport("This computer is not paired.") }
        do {
            try await client.openDesktopApp()
        } catch let error as APIError where error.isUnauthorized {
            if isCurrentTranscriptRoute(route) { status = .unauthorized }
            throw error
        }
    }

    func markRead(in target: TranscriptTarget) async {
        guard isCurrentTranscript(target) else { return }
        let nativeThreadId = state.conversationBranchesSupported ? nil : target.threadID
        if nativeThreadId != nil, case let .bot(id) = target.owner {
            guard let current = state.bots.first(where: { $0.id.utf8.elementsEqual(id.utf8) }),
                  current.threadId.utf8.elementsEqual(target.threadID.utf8), current.hidden != true else { return }
        }
        await perform(quietly: true, from: target.route) {
            switch target.owner {
            case .bot(let id): try await $0.markRead(botId: id, nativeThreadId: nativeThreadId)
            case .room(let id): try await $0.markRead(roomId: id)
            }
        }
    }

    struct TranscriptTarget: Hashable {
        fileprivate enum Owner: Hashable {
            case bot(String)
            case room(String)

            init(_ chat: Chat) {
                switch chat {
                case .bot(let bot): self = .bot(bot.id)
                case .room(let room): self = .room(room.id)
                }
            }
        }

        fileprivate let route: TranscriptRoute
        fileprivate let owner: Owner
        let threadID: String

        fileprivate func matches(_ chat: Chat, threadID: String) -> Bool {
            owner == Owner(chat) && self.threadID == threadID
        }
    }

    func transcriptTarget(for chat: Chat, threadID: String) -> TranscriptTarget? {
        guard let route = transcriptRoute else { return nil }
        let target = TranscriptTarget(route: route, owner: .init(chat), threadID: threadID)
        return isCurrentTranscript(target) ? target : nil
    }

    func isCurrentTranscript(_ target: TranscriptTarget) -> Bool {
        isCurrentTranscriptRoute(target.route) && ownsTranscript(target)
    }

    func isCurrentSendDestination(_ target: TranscriptTarget, for chat: Chat, threadID: String) -> Bool {
        !Task.isCancelled && transcriptRoute?.authority == target.route.authority
            && target.matches(chat, threadID: threadID) && ownsTranscript(target)
    }

    func rejectedSendDraft(for chat: Chat, threadID: String) -> RejectedSendDraft? {
        guard !rejectedSendDrafts.isEmpty,
              let target = transcriptTarget(for: chat, threadID: threadID) else { return nil }
        return rejectedSendDrafts[SendDestination(target)]?.first
    }

    func takeRejectedSendDraft(_ id: String, for chat: Chat, threadID: String) -> RejectedSendDraft? {
        guard let target = transcriptTarget(for: chat, threadID: threadID) else { return nil }
        let destination = SendDestination(target)
        guard var drafts = rejectedSendDrafts[destination],
              let index = drafts.firstIndex(where: { $0.id == id }) else { return nil }
        let draft = drafts.remove(at: index)
        rejectedSendDrafts[destination] = drafts.isEmpty ? nil : drafts
        return draft
    }

    private func ownsTranscript(_ target: TranscriptTarget) -> Bool {
        switch target.owner {
        case .bot(let id):
            guard let bot = state.bot(id) else { return false }
            return bot.threadId == target.threadID || bot.tasks?.contains { $0.threadId == target.threadID } == true
        case .room(let id):
            return state.rooms.contains { $0.id == id && $0.threadId == target.threadID }
        }
    }

    func isCurrentConversationAttachment(_ file: ConversationAttachment, in target: TranscriptTarget) -> Bool {
        guard target.threadID.utf8.elementsEqual(file.threadID.utf8), status == .live,
              isCurrentTranscript(target), transcriptExportRosterAuthority == target.route.authority else { return false }
        let scope: ConversationAttachment.TranscriptScope
        switch target.owner {
        case .bot(let id):
            let bots = state.bots.filter { $0.id.utf8.elementsEqual(id.utf8) }
            guard bots.count == 1, let bot = bots.first,
                  (state.viewingThreadId(forBotId: id) ?? bot.threadId).utf8.elementsEqual(target.threadID.utf8)
            else { return false }
            let primary = bot.threadId.utf8.elementsEqual(target.threadID.utf8)
            let tasks = bot.tasks?.filter { $0.threadId.utf8.elementsEqual(target.threadID.utf8) } ?? []
            guard tasks.count <= 1, primary || tasks.count == 1 else { return false }
            scope = primary ? .primary(activeLeafID: bot.activeLeafId) : .roomOrRetained
        case .room(let id):
            let rooms = state.rooms.filter { $0.id.utf8.elementsEqual(id.utf8) }
            guard rooms.count == 1, rooms.first?.threadId.utf8.elementsEqual(target.threadID.utf8) == true else { return false }
            scope = .roomOrRetained
        }
        return file.isCurrent(in: state, scope: scope)
    }

    func downloadAttachment(
        _ file: ConversationAttachment, in target: TranscriptTarget, progress: ConversationAttachmentProgressHandler? = nil
    ) async throws -> Data {
        guard isCurrentConversationAttachment(file, in: target), let client else { throw ConversationAttachmentError.unavailable }
        let data = try await client.conversationAttachment(file, progress: progress)
        guard isCurrentConversationAttachment(file, in: target) else { throw ConversationAttachmentError.unavailable }
        return data
    }

    struct DocumentFeedbackTarget: Hashable, Identifiable {
        fileprivate let transcript: TranscriptTarget
        fileprivate let file: ConversationAttachment
        fileprivate let prompt: Data
        let attachment: DocumentFeedbackAttachment
        var id: Self { self }
    }

    func documentFeedbackTarget(
        for chat: Chat, threadID: String, message: Message, attachment: DocumentFeedbackAttachment
    ) -> DocumentFeedbackTarget? {
        guard let transcript = transcriptTarget(for: chat, threadID: threadID),
              let prompt = message.text, attachment.isReferenced(in: message),
              let file = ConversationAttachment(threadID: threadID, message: message, path: attachment.path)
        else { return nil }
        let target = DocumentFeedbackTarget(
            transcript: transcript, file: file, prompt: Data(prompt.utf8), attachment: attachment
        )
        return isCurrentDocumentFeedback(target) ? target : nil
    }

    func isCurrentDocumentFeedback(_ target: DocumentFeedbackTarget) -> Bool {
        let transcript = target.transcript
        // Recheck the hydrated pairing and the exact visible branch on both
        // sides of the read. A changed prompt invalidates any passage offsets.
        guard isCurrentConversationAttachment(target.file, in: transcript),
              let message = state.transcript(forThread: transcript.threadID).first(where: {
                  $0.id.utf8.elementsEqual(target.file.messageID.utf8)
              }), message.text?.utf8.elementsEqual(target.prompt) == true else { return false }
        return target.attachment.isReferenced(in: message)
    }

    private func documentFeedbackDestination(for target: DocumentFeedbackTarget) -> DocumentFeedbackDestination? {
        guard isCurrentDocumentFeedback(target) else { return nil }
        let transcript = target.transcript
        switch transcript.owner {
        case .bot(let id):
            guard let bot = state.bots.first(where: { $0.id.utf8.elementsEqual(id.utf8) }),
                  bot.supportsFileComments == true, !bot.isOff,
                  bot.tasks?.contains(where: { $0.threadId.utf8.elementsEqual(transcript.threadID.utf8) && $0.archivedAt != nil }) != true
            else { return nil }
            return bot.threadId.utf8.elementsEqual(transcript.threadID.utf8) ? .activeBot(id) : .retainedBot(id)
        case .room(let id):
            guard let room = state.rooms.first(where: { $0.id.utf8.elementsEqual(id.utf8) }),
                  room.supportsFileComments == true,
                  room.tasks?.contains(where: { $0.threadId.utf8.elementsEqual(transcript.threadID.utf8) && $0.archivedAt != nil }) != true
            else { return nil }
            return .room(id)
        }
    }

    func canSendDocumentFeedback(in target: DocumentFeedbackTarget) -> Bool {
        documentFeedbackDestination(for: target) != nil
    }

    func loadDocumentFeedbackText(in target: DocumentFeedbackTarget) async throws -> String {
        guard isCurrentDocumentFeedback(target), let client else { throw CancellationError() }
        let text = try await client.documentText(for: target.attachment, in: target.file)
        guard isCurrentDocumentFeedback(target) else { throw CancellationError() }
        return text
    }

    func sendDocumentFeedback(
        _ submission: DocumentFeedbackDraft.Submission, in target: DocumentFeedbackTarget
    ) async throws {
        guard isCurrentDocumentFeedback(target), let client,
              submission.comment.path.utf8.elementsEqual(target.attachment.path.utf8) else { throw CancellationError() }
        guard let destination = documentFeedbackDestination(for: target) else {
            throw APIError.transport("This conversation cannot receive document feedback.")
        }
        try await client.sendDocumentFeedback(
            submission.comment, to: destination, threadID: target.transcript.threadID,
            idempotencyKey: submission.idempotencyKey
        )
        guard isCurrentDocumentFeedback(target) else { throw CancellationError() }
    }

    func loadOlder(in target: TranscriptTarget) async -> Bool {
        guard isCurrentTranscript(target), !state.transcript(forThread: target.threadID).isEmpty else { return false }
        // A page containing only broker cards needs a fresh persisted boundary.
        return await loadTranscriptPage(in: target, before: state.persistedTranscriptCursor(forThread: target.threadID))
    }

    /// Fetch the newest page of messages for a thread that was hydrated
    /// with only a one-message preview stub.
    ///
    /// Called from ChatView when the chat is first opened, so the main-thread
    /// text-layout cost is deferred until the user actually navigates to that
    /// chat rather than paid up front for every bot at launch.
    ///
    /// There is deliberately no "already populated" skip.  A thread holding
    /// 50+ rows can still have a hole above them: a reconnect hydrate merges
    /// only the newest-message stub, so anything that arrived while the
    /// phone was offline lands as an isolated tip, and `loadOlder` pages
    /// only backward from the oldest held row — the missed middle would
    /// never be repaired.  A missing `hasMore` entry must not skip either:
    /// it means the hydrate carried no page information for this thread,
    /// and ChatView's `.task(id:)` will not rerun for the same threadId,
    /// so skipping would pin the stub forever.  Refetching the newest page
    /// on open is the repair for both, and `merge` deduplicates by message
    /// id, so a thread that was already complete pays one redundant fetch
    /// and changes nothing.
    func loadInitialMessages(in target: TranscriptTarget) async {
        _ = await loadTranscriptPage(in: target, before: nil)
    }

    private func loadTranscriptPage(in target: TranscriptTarget, before cursor: String?) async -> Bool {
        guard let client, isCurrentTranscript(target) else { return false }
        let pendingNativeApprovals = cursor == nil ? state.pendingNativeApprovalIDs(forThread: target.threadID) : []
        let hydrationToken = state.hydrationToken
        do {
            let page = try await client.messages(threadId: target.threadID, before: cursor)
            guard isCurrentTranscript(target) else { return false }
            if cursor == nil {
                state.mergeLatestPage(
                    page, intoThread: target.threadID, pendingNativeApprovals: pendingNativeApprovals,
                    approvalsIfUnchangedSince: hydrationToken
                )
            } else {
                state.prepend(page, toThread: target.threadID)
            }
            return true
        } catch {
            if isCurrentTranscript(target) { recordActionError(error) }
            return false
        }
    }

    private func refreshNativeApprovals(after event: RuntimeEvent, using client: CompanionClient, route: TranscriptRoute) {
        guard ["turn.completed", "turn.failed", "turn.aborted"].contains(event.type),
              state.bots.contains(where: { $0.threadId.utf8.elementsEqual(event.threadId.utf8) }) else { return }
        let observed = state.pendingNativeApprovalIDs(forThread: event.threadId)
        guard !observed.isEmpty else { return }
        Task { [weak self] in
            guard let self, self.isCurrentTranscriptRoute(route),
                  let page = try? await client.messages(threadId: event.threadId, limit: 1),
                  self.isCurrentTranscriptRoute(route) else { return }
            self.state.reconcileNativeApprovals(forThread: event.threadId, observed: observed, latest: page.messages)
        }
    }

    /// Load the first page for every thread still holding only its
    /// one-message hydrate stub.
    ///
    /// `pendingApprovals` derives from held messages, and the fleet payload
    /// carries no per-thread pending signal, so a thread whose unanswered
    /// card is not its newest message is invisible to the Approvals surface
    /// and the chat list's waiting markers until its page is loaded.
    /// Backfilling the stubs — and only the stubs; a thread already holding
    /// a page is skipped — restores that derivation without returning to a
    /// bulk hydrate: the launch fetch stays at one message per thread, and
    /// this runs when the chat list goes live, off the launch path.
    func backfillStubThreads() async {
        guard let route = transcriptRoute else { return }
        let targets = state.bots.map { TranscriptTarget(route: route, owner: .bot($0.id), threadID: $0.threadId) }
            + state.rooms.map { TranscriptTarget(route: route, owner: .room($0.id), threadID: $0.threadId) }
        for target in targets {
            guard isCurrentTranscriptRoute(route) else { return }
            guard (state.messages[target.threadID]?.count ?? 0) < 50,
                  state.hasMore[target.threadID] ?? true else { continue }
            await loadInitialMessages(in: target)
        }
    }

    func image(threadId: String, messageId: String) async -> Data? {
        try? await client?.image(threadId: threadId, messageId: messageId)
    }

    func conversationImages(in target: TranscriptTarget) -> [ConversationImage] {
        guard isCurrentTranscript(target) else { return [] }
        return ConversationImage.ordered(
            in: state.visibleTranscript(forThread: target.threadID), includesHostedImages: nativeChatTextOnly != true
        )
    }

    func isCurrentConversationImageOriginal(_ reference: ConversationImage, in target: TranscriptTarget) -> Bool {
        guard !Task.isCancelled, status == .live, nativeChatTextOnly != true,
              isCurrentTranscript(target), transcriptExportRosterAuthority == target.route.authority,
              conversationImages(in: target).contains(reference) else { return false }
        let scope: ConversationAttachment.TranscriptScope
        switch target.owner {
        case .bot(let id):
            let bots = state.bots.filter { $0.id.utf8.elementsEqual(id.utf8) }
            guard bots.count == 1, let bot = bots.first, bot.hidden != true,
                  (state.viewingThreadId(forBotId: id) ?? bot.threadId).utf8.elementsEqual(target.threadID.utf8)
            else { return false }
            scope = bot.threadId.utf8.elementsEqual(target.threadID.utf8)
                ? .primary(activeLeafID: bot.activeLeafId) : .roomOrRetained
        case .room(let id):
            let rooms = state.rooms.filter { $0.id.utf8.elementsEqual(id.utf8) }
            guard rooms.count == 1, let room = rooms.first,
                  room.threadId.utf8.elementsEqual(target.threadID.utf8) else { return false }
            scope = .roomOrRetained
        }
        return reference.isCurrentOriginal(in: state, threadID: target.threadID, scope: scope)
    }

    func conversationImageOriginal(_ reference: ConversationImage, in target: TranscriptTarget) async -> Data? {
        guard isCurrentConversationImageOriginal(reference, in: target), let client else { return nil }
        let data = try? await client.originalImage(for: reference)
        guard isCurrentConversationImageOriginal(reference, in: target) else { return nil }
        return data
    }

    func conversationImageData(_ reference: ConversationImage, in target: TranscriptTarget) async -> Data? {
        guard conversationImages(in: target).contains(reference), let client,
              let row = state.messages[target.threadID]?.first(where: { $0.id == reference.id.messageID }),
              ConversationImage.references(in: row, includesHostedImages: nativeChatTextOnly != true).contains(reference) else { return nil }
        let data: Data?
        switch reference.id.origin {
        case .screenshot:
            if let png = row.png, png.utf8.count <= ChatAttachments.imageMaxBytes * 2,
               let inline = Data(base64Encoded: png) {
                data = inline
            } else if nativeChatTextOnly != true, row.hasImage == true, ConversationImage.isRouteID(target.threadID) {
                data = try? await client.image(threadId: target.threadID, messageId: row.id)
            } else {
                return nil
            }
        case .attachment(_, let path):
            guard let fetch = ConversationImage.attachmentFetchPath(path) else { return nil }
            data = await avatarData(forPath: fetch)
        }
        guard conversationImages(in: target).contains(reference), let data,
              data.count <= ChatAttachments.imageMaxBytes else { return nil }
        return data
    }

    struct SearchRoute: Hashable {
        fileprivate let transcript: TranscriptRoute
    }

    var searchRoute: SearchRoute? {
        guard let route = transcriptRoute, transcriptExportRosterAuthority == route.authority,
              status != .unauthorized else { return nil }
        return SearchRoute(transcript: route)
    }

    struct SearchLanding: Identifiable {
        let route: SearchRoute
        let transcript: SearchTranscript
        let messages: [Message]

        var id: Data { Data(transcript.hit.id.utf8) }
        var hit: SearchHit { transcript.hit }
    }

    func search(_ query: String, on route: SearchRoute) async throws -> [SearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.utf8.count <= CompanionFieldLimits.searchQuery else { return [] }
        guard route == searchRoute, !Task.isCancelled, let client else { throw CancellationError() }
        let hits = try await client.search(trimmed)
        guard route == searchRoute, !Task.isCancelled else { throw CancellationError() }
        return hits
    }

    func canDisplaySearchHit(_ hit: SearchHit, on route: SearchRoute) -> Bool {
        guard route == searchRoute, let pairingID = transcriptPairingID else { return false }
        return SearchTranscript(hit: hit, pairingID: pairingID).owner(in: state, pairingID: pairingID) != nil
    }

    func loadSearchHit(_ hit: SearchHit, on route: SearchRoute) async throws -> SearchLanding {
        guard route == searchRoute, !Task.isCancelled, let client, let pairingID = transcriptPairingID
        else { throw CancellationError() }
        let transcript = SearchTranscript(hit: hit, pairingID: pairingID)
        guard transcript.owner(in: state, pairingID: pairingID) != nil else {
            throw APIError.status(code: 404, message: "That conversation is no longer available.")
        }
        let page = try await client.messages(threadId: hit.threadId, around: hit.messageId, limit: 25)
        guard route == searchRoute, !Task.isCancelled else { throw CancellationError() }
        guard transcript.owner(in: state, pairingID: transcriptPairingID) != nil,
              transcript.containsAnchor(in: page.messages) else {
            throw APIError.status(code: 404, message: "That message is no longer available.")
        }
        return SearchLanding(route: route, transcript: transcript, messages: page.messages)
    }

    func canPresentSearchLanding(_ landing: SearchLanding) -> Bool {
        landing.route == searchRoute
            && landing.transcript.owner(in: state, pairingID: transcriptPairingID) != nil
    }

    /// Only scroll a held active transcript. An isolated result window has
    /// its own read-only presentation and never changes the task or draft.
    func openSearchHitInActiveChat(_ landing: SearchLanding) -> Chat? {
        guard landing.route == searchRoute, !Task.isCancelled,
              let owner = landing.transcript.owner(in: state, pairingID: transcriptPairingID),
              landing.transcript.hasUnambiguousScrollAnchor(in: landing.messages),
              landing.transcript.canScrollInPlace(in: state, owner: owner) else { return nil }
        let chat: Chat
        switch owner {
        case .bot(let bot): chat = .bot(bot)
        case .room(let room): chat = .room(room)
        }
        guard let target = transcriptTarget(for: chat, threadID: landing.hit.threadId) else { return nil }
        searchFocusedTarget = target
        focusedMessageId = landing.hit.messageId
        return chat
    }

    func focusedMessage(in target: TranscriptTarget?) -> String? {
        if let searchFocusedTarget, target != searchFocusedTarget { return nil }
        return focusedMessageId
    }

    func consumeFocus(_ messageId: String) {
        if focusedMessageId == messageId {
            focusedMessageId = nil
            searchFocusedTarget = nil
        }
        if notificationFocusedMessageID == messageId { notificationFocusedMessageID = nil }
    }

    func createTask(for bot: Bot, title: String?) async {
        guard let client else { return }
        do { state.apply(.bot(try await client.createTask(botId: bot.id, title: title))) }
        catch { recordActionError(error) }
    }

    func switchTask(_ task: BotTask, for bot: Bot) async {
        guard let client, task.threadId != bot.threadId else { return }
        do { state.apply(.bot(try await client.switchTask(botId: bot.id, threadId: task.threadId))) }
        catch { recordActionError(error) }
    }

    /// Open a retained thread for reading without making it the execution
    /// target. Passive: the pin moves, `Bot.threadId` does not, so the
    /// running turn is untouched and `switchTask` is never called. The
    /// busy gate stays exactly where it was — on switching alone.
    func viewThread(_ task: BotTask, for bot: Bot) async {
        guard task.threadId != bot.threadId,
              (bot.tasks ?? []).contains(where: { $0.threadId == task.threadId })
        else {
            if task.threadId == bot.threadId { showActiveThread(for: bot) }
            return
        }
        // Only a retained, non-active thread needs its own page; the active
        // thread already lives on the bot. Reading never consults busy —
        // that guard stays on switching alone.
        if let target = transcriptTarget(for: .bot(bot), threadID: task.threadId) {
            await loadViewedThread(in: target, botID: bot.id)
        }
    }

    private func loadViewedThread(in target: TranscriptTarget, botID: String) async {
        guard let client, isCurrentTranscript(target),
              state.viewThread(botId: botID, threadId: target.threadID),
              threadViewFetches.insert(target).inserted else { return }
        defer {
            threadViewFetches.remove(target)
            if transcriptRoute == target.route, state.loadingThread[target.threadID] == true {
                state.threadTranscriptFailed(threadId: target.threadID)
            }
        }
        do {
            let page = try await client.messages(threadId: target.threadID)
            guard isCurrentTranscript(target) else { return }
            state.threadTranscriptLoaded(
                threadId: target.threadID,
                messages: page.messages,
                hasMore: page.hasMore
            )
        } catch {
            if isCurrentTranscript(target) { recordActionError(error) }
        }
    }

    /// Return to the bot's active thread from a viewed one.
    func showActiveThread(for bot: Bot) {
        state.viewThread(botId: bot.id, threadId: nil)
    }

    /// Fetch the viewed thread's first page when its screen appears without
    /// one — the store answers whether a fetch is still needed, so only a
    /// fetched page suppresses it; frames that landed first are buffered
    /// and merge after the page instead.
    func ensureViewedThreadLoaded(in target: TranscriptTarget) async {
        guard case .bot(let id) = target.owner,
              state.viewingThreadId(forBotId: id) == target.threadID else { return }
        await loadViewedThread(in: target, botID: id)
    }

    func renameTask(_ task: BotTask, for bot: Bot, title: String) async {
        guard let client else { return }
        do {
            try await client.renameTask(botId: bot.id, threadId: task.threadId, title: title)
            await refresh()
        } catch { recordActionError(error) }
    }

    /// Snooze one thread, or wake it with nil.  Refreshes rather than
    /// guessing: the harness heals a deadline that has already passed, so
    /// what it hands back is the only reading of "asleep" worth painting.
    @discardableResult
    func snoozeTask(_ task: BotTask, for bot: Bot, snoozedUntil: Double?) async -> Bool {
        guard let client else { return false }
        do {
            try await client.snoozeTask(botId: bot.id, threadId: task.threadId, snoozedUntil: snoozedUntil)
            await refresh()
            return true
        } catch {
            recordActionError(error)
            return false
        }
    }

    private var archiveRequests: Set<TranscriptTarget> = []

    func setThreadArchived(_ archived: Bool, task: BotTask, bot: Bot, target: TranscriptTarget) async throws {
        guard let client, task.supportsThreadArchive == true,
              target.matches(.bot(bot), threadID: task.threadId), isCurrentTranscript(target),
              let live = state.bot(bot.id)?.tasks?.first(where: { $0.threadId == task.threadId }),
              live.supportsThreadArchive == true,
              live.archivedAt == task.archivedAt, archiveRequests.insert(target).inserted else { return }
        defer { archiveRequests.remove(target) }
        do {
            let reply = try await client.archiveTask(botId: bot.id, threadId: task.threadId, archived: archived)
            guard isCurrentTranscript(target) else { return }
            state.applyArchiveReply(reply, botID: bot.id, original: task, archived: archived)
        } catch {
            if isCurrentTranscript(target) { throw error }
        }
    }

    func deleteTask(_ task: BotTask, for bot: Bot) async {
        guard let client else { return }
        do { state.apply(.bot(try await client.deleteTask(botId: bot.id, threadId: task.threadId))) }
        catch { recordActionError(error) }
    }

    // MARK: - Roster organization
    //
    // Archive, Restore, Pin, Mark As Unread, Make Chief Of Staff, Move To
    // Section, Pin Message, and Delete.  Each applies the harness's answer
    // as soon as it arrives, the way `updateProfile` does, instead of waiting
    // for the stream frame that follows.  The rules about what may be asked
    // live in `BotOrganize`.

    /// The bot PATCH, throwing the harness's refusal so a caller inside a
    /// sheet can show it there.  No pairing reads as a cancelled tap: the
    /// same silence every other action here gives it.
    @MainActor
    func applyOrganize(_ patch: BotOrganizePatch, to bot: Bot) async throws -> Bot {
        guard let client, !patch.isEmpty else { throw CancellationError() }
        let updated = try await client.organizeBot(id: bot.id, patch: patch)
        // A new Chief of Staff demotes the old one in its section.  The
        // harness sends that bot as its own frame too; folding it in now
        // keeps the roster from showing two at once.  A bot deleted while the
        // request was in flight is not put back (`botsToApply`).
        for folded in BotOrganize.botsToApply(after: updated, in: state.bots) {
            state.apply(.bot(folded))
        }
        return updated
    }

    /// `applyOrganize`, reporting a refusal through `actionError`.
    @MainActor
    @discardableResult
    func organizeBot(_ bot: Bot, _ patch: BotOrganizePatch) async -> Bot? {
        do {
            return try await applyOrganize(patch, to: bot)
        } catch {
            recordActionError(error)
            return nil
        }
    }

    /// Delete a bot for good.  Throws the harness's refusal (a running Local
    /// VM action is a 409 with a sentence) so the caller decides where to
    /// show it.  On success the bot leaves `state` now rather than when the
    /// `bot.deleted` frame lands, so no screen is left showing it.
    @MainActor
    func deleteBot(_ bot: Bot) async throws {
        guard let client else { throw CancellationError() }
        try await client.deleteBot(id: bot.id)
        state.apply(.botDeleted(botId: bot.id))
    }

    /// Delete a room and its transcripts.  Same shape as `deleteBot`.
    @MainActor
    func deleteRoom(_ room: Room) async throws {
        guard let client else { throw CancellationError() }
        try await client.deleteRoom(id: room.id)
        state.apply(.roomDeleted(groupId: room.id))
    }

    /// Move To Section for a room.  A blank or nil name takes it out.
    @MainActor
    @discardableResult
    func moveRoom(_ room: Room, toSection section: String?) async -> Bool {
        let value: BotProfilePatch.SectionString
        if let name = BotOrganize.normalizedSection(section) {
            value = .set(name)
        } else {
            value = .clear
        }
        return await patchRoom(room, RoomPatch(section: value))
    }

    func messagePinTarget(for chat: Chat, threadID: String) -> TranscriptTarget? {
        guard let target = transcriptTarget(for: chat, threadID: threadID) else { return nil }
        switch chat {
        case .bot:
            return botMessagePinDestination(for: target) == nil ? nil : target
        case let .room(room):
            return room.supportsScopedMessagePins == true && room.threadId.utf8.elementsEqual(threadID.utf8)
                ? target : nil
        }
    }

    private func botMessagePinDestination(for target: TranscriptTarget) -> (bot: Bot, route: BotOrganize.BotMessagePinRoute)? {
        guard status == .live, isCurrentTranscript(target), transcriptExportRosterAuthority == target.route.authority,
              case let .bot(id) = target.owner,
              let bot = state.bots.first(where: { $0.id.utf8.elementsEqual(id.utf8) }),
              bot.threadId.utf8.elementsEqual(target.threadID.utf8), bot.hidden != true,
              state.viewingThreadId(forBotId: id) == nil,
              bot.tasks?.contains(where: {
                  $0.threadId.utf8.elementsEqual(target.threadID.utf8) && $0.archivedAt != nil
              }) != true,
              let route = BotOrganize.botMessagePinRoute(
                  nativeChatTextOnly: nativeChatTextOnly,
                  supportsConversationBranches: state.conversationBranchesSupported,
                  supportsScopedMessagePins: bot.supportsScopedMessagePins
              ) else { return nil }
        return (bot, route)
    }

    /// Pin Message, or unpin with nil, in a bot chat or a room.
    @MainActor
    @discardableResult
    func pinMessage(_ messageId: String?, replacing expectedId: String?, in chat: Chat, target: TranscriptTarget?) async -> Bool {
        switch chat {
        case let .bot(bot):
            guard let target, let destination = botMessagePinDestination(for: target),
                  destination.bot.id.utf8.elementsEqual(bot.id.utf8),
                  target.threadID.utf8.elementsEqual(bot.threadId.utf8),
                  destination.bot.pinnedMessageId == expectedId, let selectedId = messageId ?? expectedId,
                  let visible = state.confirmedVisibleTranscript(
                      forThread: target.threadID, activeLeafId: destination.bot.activeLeafId
                  ),
                  visible.contains(where: {
                      $0.id.utf8.elementsEqual(selectedId.utf8) && BotOrganize.canPin($0)
                  }), let client else { return false }
            func stillCurrent() -> Bool {
                botMessagePinDestination(for: target)?.route == destination.route
            }
            do {
                switch destination.route {
                case .native:
                    try await client.setBotMessagePin(id: bot.id, threadId: target.threadID, pinnedMessageId: messageId,
                                                      expectedPinnedMessageId: expectedId)
                    // The ordered native profile frame owns the pin state.
                case .hosted:
                    // Hosted bot frames carry the committed pin. A delayed PATCH response
                    // can predate a new leaf, a subsequent pin or another profile edit.
                    _ = try await client.organizeBot(id: bot.id, patch: .pinMessage(messageId))
                }
                return stillCurrent()
            } catch {
                if stillCurrent() { recordActionError(error) }
                return false
            }
        case let .room(room):
            guard let target, case let .room(id) = target.owner,
                  id.utf8.elementsEqual(room.id.utf8), target.threadID.utf8.elementsEqual(room.threadId.utf8),
                  isCurrentTranscript(target), transcriptExportRosterAuthority == target.route.authority,
                  let currentRoom = state.rooms.first(where: { $0.id.utf8.elementsEqual(id.utf8) }),
                  currentRoom.threadId.utf8.elementsEqual(target.threadID.utf8), currentRoom.supportsScopedMessagePins == true,
                  currentRoom.pinnedMessageId == expectedId, let selectedId = messageId ?? expectedId,
                  state.visibleTranscript(forThread: target.threadID).contains(where: {
                      $0.id.utf8.elementsEqual(selectedId.utf8) && BotOrganize.canPin($0)
                  }),
                  let client else { return false }
            do {
                try await client.setRoomMessagePin(id: id, threadId: target.threadID, pinnedMessageId: messageId,
                                                   expectedPinnedMessageId: expectedId)
                // Room frames apply the committed pin and cannot be overwritten by a delayed response.
                return isCurrentTranscript(target)
            } catch {
                if isCurrentTranscript(target) { recordActionError(error) }
                return false
            }
        }
    }

    @MainActor
    private func patchRoom(_ room: Room, _ patch: RoomPatch) async -> Bool {
        guard let client else { return false }
        do {
            let updated = try await client.updateRoom(id: room.id, patch: patch)
            if state.rooms.contains(where: { $0.id == updated.id }) {
                state.apply(.room(updated))
            }
            return true
        } catch {
            recordActionError(error)
            return false
        }
    }

    /// Bring one message of the open chat into view, as a search hit does.
    func focus(_ messageId: String) {
        searchFocusedTarget = nil
        focusedMessageId = messageId
    }

    // MARK: - Room tasks
    //
    // A channel's separate conversations, mirrored from the bot task methods
    // above.  Create, switch and delete answer with the room as it now stands,
    // transcript included, so the answer is folded in directly.

    func createRoomTask(for room: Room, title: String?) async {
        guard let client else { return }
        do { state.apply(.room(try await client.createRoomTask(roomId: room.id, title: title))) }
        catch { recordActionError(error) }
    }

    func switchRoomTask(_ task: BotTask, for room: Room) async {
        guard let client, task.threadId != room.threadId else { return }
        do { state.apply(.room(try await client.switchRoomTask(roomId: room.id, threadId: task.threadId))) }
        catch { recordActionError(error) }
    }

    func renameRoomTask(_ task: BotTask, for room: Room, title: String) async {
        guard let client else { return }
        do {
            try await client.renameRoomTask(roomId: room.id, threadId: task.threadId, title: title)
            await refresh()
        } catch { recordActionError(error) }
    }

    func deleteRoomTask(_ task: BotTask, for room: Room) async {
        guard let client else { return }
        do { state.apply(.room(try await client.deleteRoomTask(roomId: room.id, threadId: task.threadId))) }
        catch { recordActionError(error) }
    }

    // MARK: - Agent profile

    @MainActor
    func updateRoom(
        id: String,
        name: String?,
        bulletin: String?,
        avatarCrop: AvatarCrop?,
        cwd: String? = nil,
        extraCwds: [String]? = nil,
        defaultResponder: GroupResponder? = nil,
        memberIds: [String]? = nil
    ) async -> Bool {
        guard let client else { return false }
        do {
            let patch = RoomPatch(
                name: name,
                bulletin: bulletin,
                avatarCrop: avatarCrop,
                cwd: cwd,
                extraCwds: extraCwds,
                defaultResponder: defaultResponder,
                memberIds: memberIds
            )
            let updated = try await client.updateRoom(id: id, patch: patch)
            if state.rooms.contains(where: { $0.id == updated.id }) {
                state.apply(.room(updated))
            }
            return true
        } catch {
            recordActionError(error)
            return false
        }
    }

    @MainActor
    func updateRoomAvatar(id: String, avatarUrl: String?) async {
        guard let client else { return }
        do {
            let urlVal: BotProfilePatch.AvatarURL?
            if let url = avatarUrl {
                urlVal = .set(url)
            } else {
                urlVal = .clear
            }
            let currentCrop = state.rooms.first(where: { $0.id == id })?.avatarCrop ?? .rounded
            let patch = RoomPatch(avatarUrl: urlVal, avatarCrop: currentCrop)
            let updated = try await client.updateRoom(id: id, patch: patch)
            if state.rooms.contains(where: { $0.id == updated.id }) {
                state.apply(.room(updated))
            }
        } catch {
            recordActionError(error)
        }
    }

    @MainActor
    func uploadRoomAvatar(id: String, data: Data, mime: String) async {
        guard let client else { return }
        do {
            let url = try await client.uploadAvatar(data: data, mime: mime)
            await updateRoomAvatar(id: id, avatarUrl: url)
        } catch {
            recordActionError(error)
        }
    }

    struct BotProfileTarget {
        fileprivate let route: TranscriptRoute
        fileprivate let botId: String
        fileprivate let threadId: String
    }

    func botProfileTarget(for bot: Bot) -> BotProfileTarget? {
        guard let route = transcriptRoute else { return nil }
        let target = BotProfileTarget(route: route, botId: bot.id, threadId: bot.threadId)
        return isCurrentBotProfile(target) ? target : nil
    }

    func isCurrentBotProfile(_ target: BotProfileTarget) -> Bool {
        isCurrentTranscriptRoute(target.route) && state.bots.contains {
            $0.id.utf8.elementsEqual(target.botId.utf8) && $0.threadId.utf8.elementsEqual(target.threadId.utf8)
        }
    }

    func updateNativeDisplayProfile(_ patch: BotProfilePatch, target: BotProfileTarget) async throws {
        guard isCurrentBotProfile(target), nativeChatTextOnly == true, supportsNativeBotProfile, let client else {
            throw CancellationError()
        }
        let saved = try await client.updateNativeDisplayProfile(botId: target.botId, patch: patch)
        guard isCurrentBotProfile(target) else { throw CancellationError() }
        guard saved.id.utf8.elementsEqual(target.botId.utf8), saved.threadId.utf8.elementsEqual(target.threadId.utf8) else {
            throw APIError.transport("The computer returned a different bot.")
        }
        if let requested = patch.avatarCrop, saved.avatarCrop != requested {
            throw APIError.transport("Your Mac didn’t confirm the selected face.")
        }
        // The sequenced profile change is authoritative. The HTTP response
        // must never replace a newer profile or a turn already on screen.
    }

    @MainActor
    /// `withoutDeviceVoices` is the same save for a computer that predates
    /// per-device voices.  Such a computer refuses the whole PATCH over the
    /// `voices` key, so it is sent once more without it, rather than losing a
    /// rename or a model change made in the same sheet.
    func updateProfile(
        _ patch: BotProfilePatch, for bot: Bot, withoutDeviceVoices: BotProfilePatch? = nil,
        target expected: BotProfileTarget? = nil
    ) async -> Bot? {
        guard let target = expected ?? botProfileTarget(for: bot), isCurrentBotProfile(target),
              target.botId.utf8.elementsEqual(bot.id.utf8), nativeChatTextOnly != true, let client else { return nil }
        do {
            let updated: Bot
            do {
                updated = try await client.updateProfile(botId: bot.id, patch: patch)
            } catch let refusal where withoutDeviceVoices != nil && BotVoiceEdit.isDeviceVoicesUnsupported(refusal) {
                guard let fallback = withoutDeviceVoices, isCurrentBotProfile(target), nativeChatTextOnly != true else { return nil }
                updated = try await client.updateProfile(botId: bot.id, patch: fallback)
            }
            guard isCurrentBotProfile(target), updated.id.utf8.elementsEqual(target.botId.utf8) else { return nil }
            state.apply(.bot(updated))
            return updated
        } catch {
            if isCurrentBotProfile(target) { recordActionError(error) }
            return nil
        }
    }

    func uploadAvatar(
        _ data: Data, mime: String, for bot: Bot, crop: AvatarCrop, target: BotProfileTarget
    ) async -> Bot? {
        guard target.botId.utf8.elementsEqual(bot.id.utf8), let client else { return nil }
        do {
            return try await ProfileSaveGate.attachUploadedAvatar(
                whileCurrent: { isCurrentBotProfile(target) && nativeChatTextOnly == false },
                upload: { try await client.uploadAvatar(data: data, mime: mime) },
                attach: { avatarUrl in
                    await updateProfile(
                        BotProfilePatch(avatarUrl: .set(avatarUrl), avatarCrop: crop),
                        for: bot, target: target
                    )
                }
            )
        } catch {
            if isCurrentBotProfile(target) { recordActionError(error) }
            return nil
        }
    }

    func generateAvatar(prompt: String, for bot: Bot) async -> Bot? {
        guard let client else { return nil }
        do {
            let updated = try await client.generateAvatar(botId: bot.id, prompt: prompt)
            guard !Task.isCancelled else { return nil }
            state.apply(.bot(updated))
            return updated
        } catch {
            recordActionError(error)
            return nil
        }
    }

    func avatarData(forPath path: String?) async -> Data? {
        guard let path = path, let client else { return nil }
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

    private func resetAvatarCache() {
        avatarCacheGeneration += 1
        for fetch in avatarFetches.values { fetch.task.cancel() }
        avatarFetches.removeAll()
        avatarCache.removeAllObjects()
    }

    func voiceOptions() async -> [Voice] {
        guard let client else { return previewVoiceOptions ?? [] }
        do { return try await client.voices() }
        catch { recordActionError(error); return [] }
    }

    // MARK: - Workspace voice settings

    /// Save the workspace default voice.  Returns the refusal in words, or
    /// nil when it saved.
    @MainActor
    func updateDefaultVoice(_ voiceId: String) async -> String? {
        guard let client else {
            // The store preview has no computer; apply it here so the screen
            // can be exercised.
            guard previewVoiceOptions != nil else { return "Connect a computer first." }
            config?.tts?.voice = voiceId
            return nil
        }
        let pairing = pairingGeneration
        do {
            let status = try await client.updateDefaultVoice(voiceId)
            guard pairingGeneration == pairing else { return nil }
            config = status
            return nil
        } catch {
            return isCancellation(error) ? nil : error.localizedDescription
        }
    }

    /// Replace the workspace pronunciation list.  Returns the refusal in
    /// words, or nil when it saved.
    @MainActor
    func updatePronunciations(_ list: [Pronunciation]) async -> String? {
        guard let client else {
            guard previewVoiceOptions != nil else { return "Connect a computer first." }
            config?.tts?.pronunciations = list
            return nil
        }
        let pairing = pairingGeneration
        do {
            let status = try await client.updatePronunciations(list)
            guard pairingGeneration == pairing else { return nil }
            config = status
            return nil
        } catch {
            return isCancellation(error) ? nil : error.localizedDescription
        }
    }

    func stopVoice(stoppingSynthesizer: Bool = true) {
        let wasPlaying = voiceTask != nil || voicePlayer != nil || PersonalVoiceService.shared.isSpeaking
        voiceGeneration = UUID()
        replyVoicePause?.stop()
        replyVoicePause = nil
        replyVoiceThreadID = nil
        voiceTask?.cancel()
        voiceTask = nil
        voicePrefetch?.cancel()
        voicePrefetch = nil
        voicePlayer?.stop()
        voicePlayer = nil
        resumeHostedClip = false
        voicePlayback?.finish(false)
        voicePlayback = nil
        if stoppingSynthesizer { PersonalVoiceService.shared.stop() }
        // The highlight follows the voice: an early stop clears it at once.
        // A reply read to the end keeps its short linger.
        KaraokeCenter.shared.stop()
        speakingMessageId = nil
        voiceReplyPaused = false
        speakingDraftOwner = nil
        // The interruption belonged to the read that just ended.  Left set,
        // its late end would stop the next read.
        voiceInterrupted = false
        if wasPlaying, !PersonalVoiceService.shared.isSpeaking {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    func isReadingReply(_ messageID: String, threadID: String) -> Bool {
        speakingMessageId?.utf8.elementsEqual(messageID.utf8) == true
            && replyVoiceThreadID?.utf8.elementsEqual(threadID.utf8) == true
    }

    func toggleReplyPause(_ messageID: String, threadID: String) {
        guard isReadingReply(messageID, threadID: threadID), let pause = replyVoicePause else { return }
        if pause.isPausedByListener {
            pause.release(.listener)
            voiceReplyPaused = false
            if !pause.isHeld { resumeReplyAudio(pause) }
        } else {
            pause.hold(.listener)
            voiceReplyPaused = true
            if let voicePlayer, voicePlayer.isPlaying {
                resumeHostedClip = true
                voicePlayer.pause()
            }
            KaraokeCenter.shared.active?.setPlaybackPaused(true)
            PersonalVoiceService.shared.updateUserPause(pause)
        }
    }

    func stopReplyVoice(_ messageID: String, threadID: String) {
        if isReadingReply(messageID, threadID: threadID) { stopVoice() }
    }

    private func resumeReplyAudio(_ pause: VoicePlaybackPause) {
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            if resumeHostedClip, voicePlayback?.hasFinished == false,
               let voicePlayer, !voicePlayer.play() {
                throw APIError.transport("Voice clip could not be played.")
            }
            resumeHostedClip = false
            KaraokeCenter.shared.active?.setPlaybackPaused(false)
            PersonalVoiceService.shared.updateUserPause(pause)
        } catch {
            stopVoice()
            recordActionError(error)
        }
    }

    func readDraftAloud(_ text: String, owner: UUID) {
        if speakingDraftOwner == owner { stopVoice(); return }
        let segments = SpeechProjection.segments(fromDraft: text)
        guard !segments.isEmpty else { return }
        stopVoice()
        speakingDraftOwner = owner
        let generation = voiceGeneration
        voiceTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                if UIApplication.shared.applicationState == .active {
                    try await PersonalVoiceService.shared.speakDraft(segments: segments)
                }
            } catch {
                if self?.voiceGeneration == generation, !Task.isCancelled {
                    self?.actionError = "This iPhone couldn’t read the draft aloud."
                }
            }
            if self?.voiceGeneration == generation { self?.stopVoice(stoppingSynthesizer: false) }
        }
    }

    func stopDraftVoice(owner: UUID) {
        if speakingDraftOwner == owner { stopVoice() }
    }

    /// Runs `work` with background execution time.  The `audio` background
    /// mode keeps the app running only while something plays, so a locked
    /// phone could be suspended in the silent waits of a read: the request
    /// that plans it, and a clip that is not ready when the last one ends.
    private func withVoiceBackgroundTime<T>(_ work: () async throws -> T) async rethrows -> T {
        let time = VoiceBackgroundTime()
        defer { time.end() }
        return try await work()
    }

    /// Read a bot reply aloud with the voice this bot uses on the iPhone.
    ///
    /// The harness projects the reply for speech either way.  A Personal
    /// Voice speaks those utterances here; a hosted (MiniMax) voice plays the
    /// clips progressively, the first while the next is fetched, so a long
    /// reply starts in seconds instead of waiting on every clip (which the
    /// companion's 30-second header deadline used to turn into a 504).
    func playVoice(_ message: Message, threadId: String) {
        if isReadingReply(message.id, threadID: threadId) { return }
        stopVoice()
        let bot = state.bot(forThread: threadId)
        let voiceId = bot?.voice(for: .iphone)
        let personal = BotVoice.isPersonalVoiceId(voiceId)
        // A Personal Voice can still read from the local projection without
        // a client; a hosted voice cannot.
        guard personal || client != nil else { return }
        let pause = VoicePlaybackPause()
        replyVoicePause = pause
        replyVoiceThreadID = threadId
        speakingMessageId = message.id
        let generation = voiceGeneration
        let client = self.client
        voiceTask = Task { [weak self] in
            await self?.readAloud(message, threadId: threadId, botId: bot?.id, voiceId: voiceId, client: client, pause: pause)
            if self?.voiceGeneration == generation { self?.stopVoice(stoppingSynthesizer: false) }
        }
    }

    private func readAloud(
        _ message: Message,
        threadId: String,
        botId: String?,
        voiceId: String?,
        client: CompanionClient?,
        pause: VoicePlaybackPause
    ) async {
        let engine: VoiceTelemetry.Engine = BotVoice.isPersonalVoiceId(voiceId) ? .personal : .hosted
        do {
            if let voiceId, engine == .personal {
                try await speakOnDevice(message, threadId: threadId, botId: botId, voiceId: voiceId, client: client, pause: pause)
                return
            }
            guard let client else { return }
            let answer: MessageVoice
            do {
                answer = try await withVoiceBackgroundTime {
                    try await client.messageVoice(
                        threadId: threadId, messageId: message.id, device: .iphone, progressive: true
                    )
                }
            } catch {
                if !isCancellation(error) { VoiceTelemetry.audioRequestFailed(error, stage: "post", engine: .hosted) }
                throw error
            }
            try Task.checkCancellation()
            if answer.speaksOnDevice {
                // The harness resolved a Personal Voice this phone did not
                // know about (a workspace default, or a newer choice).
                let reading = personalReading(answer, message: message)
                try await speakPersonal(
                    reading.segments, voiceId: answer.voice ?? voiceId ?? "", botId: botId,
                    karaoke: reading.script.map { (message, $0) }, pause: pause
                )
            } else {
                try await playHostedClips(answer, threadId: threadId, message: message, client: client, pause: pause)
            }
        } catch {
            guard !isCancellation(error), !Task.isCancelled else { return }
            VoiceTelemetry.playbackFailed(error, engine: engine)
            recordActionError(error)
        }
    }

    /// A Personal Voice reads the harness's projection of the reply (no
    /// markdown, URLs, or code), falling back to the same rules on this
    /// phone only when the computer cannot answer.  Speaking on the device
    /// never bills, so a reply over the hosted clip limit (413) is still
    /// read in full from the local projection.
    private func speakOnDevice(
        _ message: Message,
        threadId: String,
        botId: String?,
        voiceId: String,
        client: CompanionClient?,
        pause: VoicePlaybackPause
    ) async throws {
        var answered: MessageVoice?
        var speakWith = voiceId
        if let client {
            // Only the request may fall back to the local projection.  A
            // failure while playing hosted clips below is a playback failure.
            var answer: MessageVoice?
            do {
                answer = try await withVoiceBackgroundTime {
                    try await client.messageVoice(
                        threadId: threadId, messageId: message.id, device: .iphone, progressive: true
                    )
                }
            } catch {
                if isCancellation(error) || Task.isCancelled { throw error }
                VoiceTelemetry.audioRequestFailed(error, stage: "post", engine: .personal)
            }
            try Task.checkCancellation()
            if let answer {
                guard answer.speaksOnDevice else {
                    // The computer resolved a hosted voice for this iPhone;
                    // this phone's copy of the bot is older.  Play its clips.
                    try await playHostedClips(answer, threadId: threadId, message: message, client: client, pause: pause)
                    return
                }
                answered = answer
                if let resolved = answer.voice, BotVoice.isPersonalVoiceId(resolved) { speakWith = resolved }
            }
        }
        let reading = personalReading(answered, message: message)
        try await speakPersonal(
            reading.segments,
            voiceId: speakWith,
            botId: botId,
            karaoke: reading.script.map { (message, $0) }, pause: pause
        )
    }

    /// What a Personal Voice reads for `message`, and the karaoke script
    /// that follows it.  The harness's utterances when it answered: the
    /// distilled rewrite by default (aligned to the message without spans),
    /// or the written script with its spans (`script: "written"`).  Without
    /// an answer this phone projects the reply itself, and the highlight
    /// follows that projection without spans, anchored on words that occur
    /// once on each side.
    private func personalReading(_ answer: MessageVoice?, message: Message) -> (segments: [SpeechSegment], script: KaraokeScript?) {
        if let answer, let utterances = answer.utterances {
            return (SpeechProjection.segments(fromUtterances: utterances), answer.karaokeScript)
        }
        let segments = SpeechProjection.segments(fromReply: message.text ?? "")
        return (segments, KaraokeScript.unguided(utterances: segments.map(\.text)))
    }

    private func speakPersonal(
        _ segments: [SpeechSegment],
        voiceId: String,
        botId: String?,
        karaoke follow: (message: Message, script: KaraokeScript)? = nil,
        pause: VoicePlaybackPause
    ) async throws {
        try await pause.waitUntilPlaying()
        let service = PersonalVoiceService.shared
        if service.authorizationStatus == .notDetermined {
            _ = await service.requestAuthorization()
            try Task.checkCancellation()
        }
        if !service.hasVoice(voiceId) { notePersonalVoiceMissing(botId: botId, voiceId: voiceId) }
        // The bubble follows each word the synthesizer reports.
        var karaoke: MessageKaraoke?
        if let follow {
            karaoke = KaraokeCenter.shared.begin(
                messageId: follow.message.id,
                messageText: follow.message.text ?? "",
                script: follow.script,
                mode: .live,
                pronunciations: config?.pronunciations ?? []
            )
            karaoke?.setChunks(segments.map(\.text))
        }
        _ = try await service.speak(segments: segments, voiceId: voiceId, playbackPause: pause) { [weak karaoke] progress in
            karaoke?.liveWord(chunk: progress.segment, location: progress.location, at: progress.at)
        }
        // A stopped read already cleared it; finish only a read that ended.
        KaraokeCenter.shared.finish(karaoke)
    }

    /// Say once per bot and voice why a different voice is reading, and
    /// where to fix it.  Playback goes on with this iPhone's own voice.
    private func notePersonalVoiceMissing(botId: String?, voiceId: String) {
        guard personalVoiceMissingNoted.insert("\(botId ?? "")|\(voiceId)").inserted else { return }
        VoiceTelemetry.personalVoiceMissing()
        let service = PersonalVoiceService.shared
        if service.authorizationStatus != .authorized {
            actionError = "BotFleet cannot use Personal Voice on this iPhone, so the standard voice is reading instead.\u{00A0} Allow it in Settings > Accessibility > Personal Voice, or choose another voice for this iPhone in the bot's profile."
        } else if service.personalVoices.isEmpty {
            actionError = "This bot's iPhone voice is a Personal Voice from another device, so the standard voice is reading instead.\u{00A0} Choose a voice for this iPhone in the bot's profile."
        } else {
            actionError = "This bot's iPhone voice is a Personal Voice from another device, so your Personal Voice on this iPhone is reading instead.\u{00A0} Choose a voice for this iPhone in the bot's profile."
        }
    }

    /// Plays every clip of a hosted reply in order, fetching the next clip
    /// while the current one plays.  Walks `0..<total`, not the clips that
    /// were ready when the harness answered.
    private func playHostedClips(
        _ answer: MessageVoice,
        threadId: String,
        message: Message,
        client: CompanionClient,
        pause: VoicePlaybackPause
    ) async throws {
        let messageId = message.id
        let total = answer.clipCount
        guard total > 0 else { return }
        try await pause.waitUntilPlaying()
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playback, mode: .spokenAudio)
        try audioSession.setActive(true)
        // Karaoke over the message, one clip per utterance, for the
        // distilled script and the written one alike: each word's time is
        // proportional to its place in its clip, and a clip's real length
        // replaces the estimate once it plays.
        var karaoke: MessageKaraoke?
        if let script = answer.karaokeScript, script.utterances.count == total {
            karaoke = KaraokeCenter.shared.begin(
                messageId: messageId,
                messageText: message.text ?? "",
                script: script,
                mode: .clips,
                pronunciations: config?.pronunciations ?? []
            )
        }
        var next = prefetchClip(0, threadId: threadId, messageId: messageId, client: client)
        for index in 0..<total {
            let data: Data
            do {
                // Usually already fetched while the last clip played.  When
                // it is not, nothing plays during this wait.
                let pending = next
                data = try await withVoiceBackgroundTime { try await pending.value }
            } catch {
                if !isCancellation(error) { VoiceTelemetry.audioRequestFailed(error, stage: "clip", engine: .hosted) }
                throw error
            }
            try await pause.waitUntilPlaying()
            if index + 1 < total {
                next = prefetchClip(index + 1, threadId: threadId, messageId: messageId, client: client)
            }
            try await playClip(data, karaoke: karaoke, index: index)
        }
        KaraokeCenter.shared.finish(karaoke)
    }

    private func prefetchClip(_ index: Int, threadId: String, messageId: String, client: CompanionClient) -> Task<Data, Error> {
        let task = Task { [weak self] () async throws -> Data in
            guard let self else { throw CancellationError() }
            return try await self.fetchClip(index, threadId: threadId, messageId: messageId, client: client)
        }
        voicePrefetch = task
        return task
    }

    /// One clip, with the bounded retries the harness asks for: a clip still
    /// being made answers 425, and a job the harness forgot answers 404 and
    /// is resumed with one more progressive POST.
    private func fetchClip(_ index: Int, threadId: String, messageId: String, client: CompanionClient) async throws -> Data {
        var policy = VoiceClipFetchPolicy()
        while true {
            do {
                return try await client.voiceClip(threadId: threadId, messageId: messageId, index: index, device: .iphone)
            } catch {
                if isCancellation(error) { throw error }
                switch policy.decide(statusCode: (error as? APIError)?.statusCode) {
                case let .retry(after):
                    try await Task.sleep(nanoseconds: UInt64(after * 1_000_000_000))
                case .resume:
                    _ = try await client.messageVoice(threadId: threadId, messageId: messageId, device: .iphone, progressive: true)
                case .fail:
                    throw error
                }
            }
        }
    }

    /// Plays one clip to its end.  Waits on the player's delegate rather
    /// than polling isPlaying, which an interruption also turns false.
    private func playClip(_ data: Data, karaoke: MessageKaraoke? = nil, index: Int = 0) async throws {
        let player = try AVAudioPlayer(data: data)
        let playback = ClipPlayback()
        player.delegate = playback
        player.enableRate = true
        player.rate = messagePlaybackSpeed.rate
        guard player.prepareToPlay(), player.play() else { throw APIError.transport("Voice clip could not be played.") }
        voicePlayer = player
        voicePlayback = playback
        karaoke?.attachClip(index, player: player)
        let finished = await withTaskCancellationHandler {
            await playback.wait()
        } onCancel: {
            Task { @MainActor in playback.finish(false) }
        }
        karaoke?.detachClip(index, finished: finished)
        if voicePlayback === playback {
            voicePlayback = nil
            voicePlayer = nil
            resumeHostedClip = false
        }
        try Task.checkCancellation()
        guard finished else { throw APIError.transport("Voice clip could not be played.") }
    }

    /// Calls, Siri, and alarms pause playback; unplugged headphones stop it.
    /// A Personal Voice read also handles these in PersonalVoiceService.
    private func observeVoiceAudioSession() {
        guard !voiceObserversInstalled else { return }
        voiceObserversInstalled = true
        let center = NotificationCenter.default
        voiceAudioObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let typeRaw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            MainActor.assumeIsolated { self?.handleVoiceInterruption(typeRaw: typeRaw, optionsRaw: optionsRaw) }
        })
        voiceAudioObservers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] note in
            let reasonRaw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            MainActor.assumeIsolated {
                guard let self, self.speakingMessageId != nil || self.speakingDraftOwner != nil,
                      reasonRaw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:)) == .oldDeviceUnavailable
                else { return }
                self.stopVoice()
            }
        })
    }

    private func handleVoiceInterruption(typeRaw: UInt?, optionsRaw: UInt?) {
        guard let type = typeRaw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) else { return }
        if type == .began {
            if speakingDraftOwner != nil { stopVoice(); return }
            voiceInterrupted = speakingMessageId != nil
            if let pause = replyVoicePause {
                pause.hold(.interruption)
                if voicePlayback?.hasFinished == false { resumeHostedClip = true }
                KaraokeCenter.shared.active?.setPlaybackPaused(true)
            }
            return
        }
        // Only an interruption a read saw begin; a stale end must not stop
        // a read that started after it.
        guard type == .ended, voiceInterrupted else { return }
        voiceInterrupted = false
        guard speakingMessageId != nil else { return }
        // The system already paused the player when the interruption began.
        guard AVAudioSession.InterruptionOptions(rawValue: optionsRaw ?? 0).contains(.shouldResume) else {
            if let pause = replyVoicePause, pause.isPausedByListener {
                pause.release(.interruption)
            } else {
                stopVoice()
            }
            return
        }
        if let pause = replyVoicePause {
            pause.release(.interruption)
            if !pause.isHeld { resumeReplyAudio(pause) }
        } else {
            try? AVAudioSession.sharedInstance().setActive(true)
            voicePlayer?.play()
        }
    }

    func playRecording(_ message: Message, threadId: String) {
        if speakingMessageId == message.id { stopVoice(); return }
        guard message.recording != nil, let client else { return }
        stopVoice()
        speakingMessageId = message.id
        let generation = voiceGeneration
        voiceTask = Task { [weak self] in
            do {
                let data = try await client.recording(threadId: threadId, messageId: message.id)
                try Task.checkCancellation()
                let audioSession = AVAudioSession.sharedInstance()
                try audioSession.setCategory(.playback, mode: .spokenAudio)
                try audioSession.setActive(true)
                let player = try AVAudioPlayer(data: data)
                player.enableRate = true
                player.rate = (self?.messagePlaybackSpeed ?? .normal).rate
                guard player.prepareToPlay(), player.play() else { throw APIError.transport("Recording could not be played.") }
                self?.voicePlayer = player
                while player.isPlaying && !Task.isCancelled {
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
            } catch {
                if !Task.isCancelled { self?.recordActionError(error) }
            }
            if self?.voiceGeneration == generation { self?.stopVoice() }
        }
    }

    struct RecordingReviewTarget: Identifiable {
        let id = UUID()
        let draft: PhoneRecordingDraft
        fileprivate let source: TranscriptTarget
        fileprivate let generation: Int
    }

    func recordingReviewTarget(for chat: Chat, threadID: String, message: Message) -> RecordingReviewTarget? {
        guard let source = transcriptTarget(for: chat, threadID: threadID),
              invalidRecordingAuthority != source.route.authority,
              let draft = PhoneRecordingDraft(threadID: threadID, message: message) else { return nil }
        return RecordingReviewTarget(draft: draft, source: source, generation: chatRouteGeneration)
    }

    private func recordingReviewRow(_ target: RecordingReviewTarget) -> Message? {
        let source = target.source
        let thread = source.threadID
        guard target.generation == chatRouteGeneration, status == .live, isCurrentTranscript(source),
              transcriptExportRosterAuthority == source.route.authority else { return nil }
        let leaf: String?
        switch source.owner {
        case .bot(let id):
            let bots = state.bots.filter { $0.id.utf8.elementsEqual(id.utf8) }
            guard bots.count == 1, let bot = bots.first, bot.hidden != true,
                  bot.threadId.utf8.elementsEqual(thread.utf8), state.viewingThreadId(forBotId: id) == nil,
                  !state.conversationBranchesSupported || bot.activeLeafId?.isEmpty == false,
                  bot.tasks?.contains(where: { $0.threadId == thread && $0.archivedAt != nil }) != true
            else { return nil }
            leaf = bot.activeLeafId
        case .room(let id):
            let rooms = state.rooms.filter { $0.id.utf8.elementsEqual(id.utf8) }
            guard rooms.count == 1, let room = rooms.first, room.threadId.utf8.elementsEqual(thread.utf8),
                  room.tasks?.contains(where: { $0.threadId == thread && $0.archivedAt != nil }) != true
            else { return nil }
            leaf = nil
        }
        let rows = state.transcript(forThread: thread)
        guard Set(rows.map(\.id)).count == rows.count,
              let visible = state.confirmedVisibleTranscript(forThread: thread, activeLeafId: leaf) else { return nil }
        return visible.first { $0.id.utf8.elementsEqual(target.draft.messageID.utf8) }
    }

    func saveRecordingReview(
        _ target: RecordingReviewTarget, correction: String, comment: String
    ) async -> Bool {
        var draft = target.draft
        draft.correction = correction
        draft.comment = comment
        guard let client, draft.hasChanges, draft.withinLimit,
              invalidRecordingAuthority != target.source.route.authority,
              let row = recordingReviewRow(target), draft.matches(row) else { return false }
        do {
            let receipt = try await client.reviewRecording(
                draft, conditional: scopedRecordingAuthority == target.source.route.authority
            )
            guard let current = recordingReviewRow(target),
                  let confirmed = draft.verifiedMessage(from: receipt, current: current) else { return false }
            state.apply(.messagePatch(threadId: draft.threadID, message: confirmed))
            return true
        } catch {
            if let api = error as? APIError, api.isUnauthorized, isCurrentTranscriptRoute(target.source.route) {
                status = .unauthorized
            }
            return false
        }
    }

    func previewVoice(_ voiceId: String, for bot: Bot) async -> Data? {
        guard let client else { return nil }
        do { return try await client.previewVoice(text: "Hello, I'm \(bot.name).", voiceId: voiceId) }
        catch { recordActionError(error); return nil }
    }

    @MainActor
    func configStatus() async -> ConfigStatus? {
        // Departure can await saveProfile() then enqueue saveRoomTimeout(),
        // replacing `settingsUpdateTail` and bumping generation while a single
        // await of the prior tail is suspended.  Keep awaiting until generation
        // is unchanged across an await of the current tail (tail stable), then
        // capture that generation for the GET guard so we never run concurrent
        // with a replacement PATCH and apply a stale full status last.
        let generation: Int
        while true {
            let generationAtAwait = settingsUpdateGeneration
            _ = await settingsUpdateTail?.value
            if settingsUpdateGeneration == generationAtAwait {
                generation = generationAtAwait
                break
            }
        }
        guard let client else { return previewVoiceOptions == nil ? nil : config }
        let status = try? await client.config()
        guard let status else { return nil }
        guard settingsUpdateGeneration == generation else { return nil }
        self.config = status
        return status
    }

    @MainActor
    func updateBotListSortMode(_ mode: BotListSortMode) async -> ConfigStatus? {
        guard let client else { return nil }
        do {
            let status = try await client.updateBotListOrder(mode: mode, order: nil)
            config = status
            return status
        } catch let error as APIError where error.isUnauthorized {
            status = .unauthorized
            return nil
        } catch {
            recordActionError(error)
            return nil
        }
    }

    func saveBotListOrder(_ order: [String]) async {
        guard let client else { return }
        do {
            config = try await client.updateBotListOrder(mode: nil, order: order)
        } catch let error as APIError where error.isUnauthorized {
            status = .unauthorized
        } catch {
            recordActionError(error)
        }
    }

    /// A bot dropped onto another in the list takes the target's place in
    /// the manual order.  Only bots move: rooms and sections keep their
    /// places, and the order is built from the bots as displayed.
    func dropBot(_ draggedId: String, onto targetId: String, inGroup groupBotIds: [String]) async {
        guard BotListSortMode(configValue: config?.botListSortMode) == .manual else { return }
        let bots = state.chatSummaries.filter {
            if case .bot = $0.chat { return true } else { return false }
        }
        let displayed = BotListOrdering.manuallyOrdered(bots, order: config?.botListOrder ?? []) { $0.chat.id }
            .map { $0.chat.id }
        let next = BotListOrdering.orderAfterDrop(
            displayedIds: displayed,
            groupIds: groupBotIds,
            draggedId: draggedId,
            targetId: targetId
        )
        guard next != displayed else { return }
        await saveBotListOrder(next)
    }

    /// Save the order of the sections after a drag.  The harness holds
    /// it, so the Mac reads the same order.
    func saveSidebarSectionOrder(_ order: [String]) async {
        guard let client else { return }
        do {
            config = try await client.updateSidebarSectionOrder(order)
        } catch let error as APIError where error.isUnauthorized {
            status = .unauthorized
        } catch {
            recordActionError(error)
        }
    }

    func dropSection(_ dragged: String, onto target: String) async {
        var names = BotOrganize.sectionNames(
            bots: state.bots,
            rooms: state.rooms,
            order: config?.sidebarSectionOrder ?? []
        )
        guard let from = names.firstIndex(of: dragged), let to = names.firstIndex(of: target), from != to else { return }
        names.remove(at: from)
        names.insert(dragged, at: to)
        await saveSidebarSectionOrder(names)
    }

    func updateBusySendDefault(_ busySendDefault: String) async -> ConfigStatus? {
        guard let client else { return nil }
        do {
            let status = try await client.updateBusySendDefault(busySendDefault)
            config = status
            return status
        } catch let error as APIError where error.isUnauthorized {
            status = .unauthorized
            return nil
        } catch {
            recordActionError(error)
            return nil
        }
    }

    func updateConversationMode(_ conversationMode: String, mergeThreads: Bool = false) async -> ConfigStatus? {
        pendingConversationMode = conversationMode
        pendingConversationMergeThreads = mergeThreads
        pendingConversationModeSet = true
        let outcome = await enqueueSettingsUpdate()
        guard let outcome, outcome.conversationModeOK == true else { return nil }
        return outcome.status
    }

    @MainActor
    func updateTerminology(_ terminology: String, custom: RoomLabels? = nil) async -> ConfigStatus? {
        pendingTerminology = terminology
        pendingTerminologyCustom = custom
        pendingTerminologySet = true
        let outcome = await enqueueSettingsUpdate()
        guard let outcome, outcome.terminologyOK == true else { return nil }
        return outcome.status
    }

    @MainActor
    func updateFeatures(showToolCalls: Bool? = nil, summarizeToolCalls: Bool? = nil) async -> ConfigStatus? {
        if let showToolCalls {
            pendingFeaturesShowToolCalls = showToolCalls
        }
        if let summarizeToolCalls {
            pendingFeaturesSummarizeToolCalls = summarizeToolCalls
        }
        guard pendingFeaturesShowToolCalls != nil || pendingFeaturesSummarizeToolCalls != nil else {
            return config
        }
        let outcome = await enqueueSettingsUpdate()
        guard let outcome, outcome.featuresOK == true else { return nil }
        return outcome.status
    }

    @MainActor
    func updateRoomTurnTimeout(minutes: Int) async -> ConfigStatus? {
        pendingRoomTurnTimeoutMinutes = minutes
        pendingRoomTurnTimeout = true
        let outcome = await enqueueSettingsUpdate()
        guard let outcome, outcome.timeoutOK == true else { return nil }
        return outcome.status
    }

    /// Enable Automatic Update Checks, through `PATCH /api/auto-update`.
    /// One boolean, so it skips the coalescing queue the other settings
    /// share; it only waits out a flush already in flight, the way
    /// `configStatus()` does, so it never lands between that flush's write
    /// and the status it reads back.  The Mac Update card says the outcome
    /// in place, so nothing here raises the app-wide alert.
    @MainActor
    func setAutoUpdateEnabled(_ enabled: Bool) async -> PhoneWriteOutcome<ConfigStatus> {
        guard supportsMacHostControls else { return .failed(nil) }
        while true {
            let generationAtAwait = settingsUpdateGeneration
            _ = await settingsUpdateTail?.value
            if settingsUpdateGeneration == generationAtAwait { break }
        }
        guard supportsMacHostControls, let client, let route = transcriptRoute else { return .failed(nil) }
        do {
            let saved = try await client.setAutoUpdate(enabled: enabled)
            guard isCurrentTranscriptRoute(route), supportsMacHostControls else { return .failed(nil) }
            self.config = saved
            return .saved(saved)
        } catch let error as APIError where error.isUnauthorized {
            if isCurrentTranscriptRoute(route) { self.status = .unauthorized }
            return .failed(nil)
        } catch {
            guard isCurrentTranscriptRoute(route), !isCancellation(error) else { return .failed(nil) }
            return PhoneWriteOutcome<ConfigStatus>.failure(error)
        }
    }

    @MainActor
    func refreshLocalVmStatus() async {
        guard supportsMacHostControls, let client, !isRefreshingLocalVm else { return }
        isRefreshingLocalVm = true
        let vmHost = vmHostGeneration
        defer { if vmHostGeneration == vmHost { isRefreshingLocalVm = false } }
        let pairing = pairingGeneration
        do {
            let status = try await client.fetchLocalVmStatus()
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return }
            self.localVmStatus = status
            self.localVmError = nil
        } catch let error as APIError where error.isUnauthorized {
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return }
            self.status = .unauthorized
        } catch {
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return }
            if isCancellation(error) { return }
            self.localVmError = error.localizedDescription
        }
    }

    @MainActor
    func refreshRemoteVmStatus() async {
        guard supportsMacHostControls, let client, !isRefreshingRemoteVm else { return }
        isRefreshingRemoteVm = true
        let vmHost = vmHostGeneration
        defer { if vmHostGeneration == vmHost { isRefreshingRemoteVm = false } }
        let pairing = pairingGeneration
        do {
            let status = try await client.fetchRemoteVmStatus()
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return }
            self.remoteVmStatus = status
            self.remoteVmError = nil
        } catch let error as APIError where error.isUnauthorized {
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return }
            self.status = .unauthorized
        } catch {
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return }
            if isCancellation(error) { return }
            self.remoteVmError = error.localizedDescription
        }
    }

    @MainActor
    func runRemoteVmAction(_ action: String) async {
        guard supportsMacHostControls, let client, !isControllingRemoteVm else { return }
        isControllingRemoteVm = true
        let vmHost = vmHostGeneration
        defer { if vmHostGeneration == vmHost { isControllingRemoteVm = false } }
        remoteVmError = nil
        remoteVmActionMessage = nil
        let pairing = pairingGeneration
        do {
            let status = try await client.performRemoteVmAction(action)
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return }
            self.remoteVmStatus = status
            switch action {
            case "provision":
                self.remoteVmActionMessage = status.ready == true ? "Remote VM created and started." : "Remote VM provisioned."
            case "start":
                self.remoteVmActionMessage = status.ready == true ? "Remote VM started." : "Start requested."
            case "restart":
                self.remoteVmActionMessage = status.ready == true ? "Remote VM restarted." : "Restart requested."
            case "stop":
                self.remoteVmActionMessage = "Remote VM stopped."
            case "remove":
                self.remoteVmActionMessage = "Remote VM removed."
            default:
                self.remoteVmActionMessage = nil
            }
        } catch let error as APIError where error.isUnauthorized {
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return }
            self.status = .unauthorized
        } catch {
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return }
            if isCancellation(error) { return }
            self.remoteVmError = error.localizedDescription
        }
    }

    @MainActor
    func runLocalVmAction(_ action: String) async {
        guard supportsMacHostControls, let client, !isControllingLocalVm else { return }
        isControllingLocalVm = true
        let vmHost = vmHostGeneration
        defer { if vmHostGeneration == vmHost { isControllingLocalVm = false } }
        localVmError = nil
        localVmActionMessage = nil
        let pairing = pairingGeneration
        do {
            let status = try await client.performLocalVmAction(action)
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return }
            self.localVmStatus = status
            switch action {
            case "run":
                self.localVmActionMessage = status.ready == true ? "Local VM created and started." : "Local VM created."
            case "start":
                self.localVmActionMessage = status.ready == true ? "Local VM started." : "Start requested."
            case "restart":
                self.localVmActionMessage = status.ready == true ? "Local VM restarted." : "Restart requested."
            case "stop":
                self.localVmActionMessage = "Local VM stopped."
            case "remove":
                self.localVmActionMessage = "Local VM removed."
            default:
                self.localVmActionMessage = nil
            }
        } catch let error as APIError where error.isUnauthorized {
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return }
            self.status = .unauthorized
        } catch {
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return }
            if isCancellation(error) { return }
            self.localVmError = error.localizedDescription
        }
    }

    @MainActor
    func setMacSshEnabled(_ enabled: Bool, alias: String? = nil) async -> PhoneWriteOutcome<ConfigStatus> {
        guard supportsMacHostControls, let client else { return .failed(nil) }
        let pairing = pairingGeneration
        let vmHost = vmHostGeneration
        do {
            let saved = try await client.setMacSsh(enabled: enabled, alias: alias)
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return .failed(nil) }
            self.config = saved
            await refreshLocalVmStatus()
            return .saved(saved)
        } catch let error as APIError where error.isUnauthorized {
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return .failed(nil) }
            self.status = .unauthorized
            return .failed(nil)
        } catch {
            guard pairingGeneration == pairing, vmHostGeneration == vmHost else { return .failed(nil) }
            if isCancellation(error) { return .failed(nil) }
            return PhoneWriteOutcome<ConfigStatus>.failure(error)
        }
    }

    /// Set All Bots To Default on the Models screen.  Every bot the harness
    /// changed also arrives on the event stream as a `bot` frame, which is
    /// what updates the rows; the reply only says who was left alone.
    @MainActor
    func applyModelDefaults(
        primary: DefaultModelSlot?,
        fallbacks: [DefaultModelSlot?]
    ) async -> PhoneWriteOutcome<ApplyModelDefaultsResult> {
        guard let client else { return .failed(nil) }
        do {
            let result = try await client.applyModelDefaults(primary: primary, fallbacks: fallbacks)
            return .saved(result)
        } catch let error as APIError where error.isUnauthorized {
            self.status = .unauthorized
            return .failed(nil)
        } catch {
            if isCancellation(error) { return .failed(nil) }
            return PhoneWriteOutcome<ApplyModelDefaultsResult>.failure(error)
        }
    }

    @MainActor
    func updateProfile(name: String? = nil, email: String? = nil) async -> ConfigStatus? {
        // nil means omit (dirty-only PATCH).  Only non-nil args join the coalesce.
        if let name {
            pendingProfileName = name
            pendingProfileHasName = true
        }
        if let email {
            pendingProfileEmail = email
            pendingProfileHasEmail = true
        }
        guard pendingProfileHasName || pendingProfileHasEmail else { return config }
        let outcome = await enqueueSettingsUpdate()
        guard let outcome, outcome.profileOK == true else { return nil }
        return outcome.status
    }

    /// Chain one settings flush behind any in-flight full-config settings work.
    /// The latest generation drains every pending field group so a superseded
    /// task cannot leave another endpoint's coalesce stranded.  Superseded
    /// waiters follow `settingsUpdateTail` to that drain instead of treating
    /// latest-wins as a failed save.
    @MainActor
    private func enqueueSettingsUpdate() async -> SettingsFlushOutcome? {
        settingsUpdateGeneration += 1
        let generation = settingsUpdateGeneration
        let enqueuePairing = pairingGeneration
        let previous = settingsUpdateTail
        let task = Task<SettingsFlushOutcome?, Never> { @MainActor in
            _ = await previous?.value
            guard self.pairingGeneration == enqueuePairing else { return nil }
            // Latest-wins: a newer enqueue already holds our coalesced fields.
            // Return nil from this generation's task; the waiter below follows
            // the replacement tail so callers are not told the save failed.
            guard self.settingsUpdateGeneration == generation else { return nil }
            return await self.flushPendingSettingsMutations(
                enqueuePairing: enqueuePairing,
                generation: generation
            )
        }
        settingsUpdateTail = task
        if let outcome = await task.value {
            // Superseded flush may requeue failed fields into a newer generation
            // and still return a non-nil partial outcome (e.g. timeoutOK == false).
            // Follow that replacement like the nil supersession path so callers
            // are not told the save failed when the inheriting flush succeeds.
            if outcome.hasFailedMutation, settingsUpdateGeneration > generation {
                if let followed = await awaitSettingsFlushAfterSupersede(
                    generation: generation,
                    enqueuePairing: enqueuePairing
                ) {
                    return outcome.mergingRequeuedFollow(from: followed)
                }
            }
            return outcome
        }
        return await awaitSettingsFlushAfterSupersede(
            generation: generation,
            enqueuePairing: enqueuePairing
        )
    }

    /// After latest-wins skips our generation, await the flush that inherited
    /// our pending fields so `updateRoomTurnTimeout` (and siblings) observe
    /// that outcome instead of a false nil / "Could not save".
    @MainActor
    private func awaitSettingsFlushAfterSupersede(
        generation: Int,
        enqueuePairing: Int
    ) async -> SettingsFlushOutcome? {
        var accumulated: SettingsFlushOutcome?
        while true {
            guard pairingGeneration == enqueuePairing else { return nil }
            let generationAtAwait = settingsUpdateGeneration
            // We were still the tip and finished with nil → real failure / empty.
            guard generationAtAwait > generation else { return accumulated }
            guard let tail = settingsUpdateTail else { return accumulated }
            let outcome = await tail.value
            if let outcome {
                let merged = accumulated.map { $0.mergingRequeuedFollow(from: outcome) } ?? outcome
                // Superseded partial failure: failed fields were requeued into a
                // newer flush — keep following, preserving any successes already
                // confirmed in this chain.
                if merged.hasFailedMutation, settingsUpdateGeneration > generationAtAwait {
                    accumulated = merged
                    continue
                }
                return merged
            }
            // That tail was also superseded. Loop if a newer generation exists.
            if settingsUpdateGeneration == generationAtAwait {
                return accumulated
            }
        }
    }


    /// After a mid-flush supersede, restore profile fields that were snapshotted
    /// but never PATCHed, skipping any field a newer call already coalesced.
    @MainActor
    private func requeueUnsentProfileAfterSupersede(
        sendName: String?,
        sendEmail: String?,
        hadProfile: Bool
    ) {
        guard hadProfile else { return }
        if let sendName, !pendingProfileHasName {
            pendingProfileName = sendName
            pendingProfileHasName = true
        }
        if let sendEmail, !pendingProfileHasEmail {
            pendingProfileEmail = sendEmail
            pendingProfileHasEmail = true
        }
    }

    @MainActor
    private func requeueUnsentTimeoutAfterSupersede(
        timeoutMinutes: Int?,
        hadTimeout: Bool
    ) {
        guard hadTimeout, let timeoutMinutes, !pendingRoomTurnTimeout else { return }
        pendingRoomTurnTimeoutMinutes = timeoutMinutes
        pendingRoomTurnTimeout = true
    }

    @MainActor
    private func requeueUnsentConversationModeAfterSupersede(
        mode: String?,
        mergeThreads: Bool,
        hadMode: Bool
    ) {
        guard hadMode, let mode, !pendingConversationModeSet else { return }
        pendingConversationMode = mode
        pendingConversationMergeThreads = mergeThreads
        pendingConversationModeSet = true
    }

    @MainActor
    private func requeueUnsentTerminologyAfterSupersede(
        terminology: String?,
        custom: RoomLabels?,
        hadTerminology: Bool
    ) {
        guard hadTerminology, let terminology, !pendingTerminologySet else { return }
        pendingTerminology = terminology
        pendingTerminologyCustom = custom
        pendingTerminologySet = true
    }

    @MainActor
    private func requeueUnsentFeaturesAfterSupersede(
        show: Bool?,
        summarize: Bool?
    ) {
        if show != nil, pendingFeaturesShowToolCalls == nil {
            pendingFeaturesShowToolCalls = show
        }
        if summarize != nil, pendingFeaturesSummarizeToolCalls == nil {
            pendingFeaturesSummarizeToolCalls = summarize
        }
    }

    /// Re-queue every still-unsent snapshot after a mid-flush supersede.
    @MainActor
    private func requeueUnsentAfterSupersede(
        mode: String?,
        mergeThreads: Bool,
        hadMode: Bool,
        terminology: String?,
        terminologyCustom: RoomLabels?,
        hadTerminology: Bool,
        show: Bool?,
        summarize: Bool?,
        sendName: String?,
        sendEmail: String?,
        hadProfile: Bool,
        timeoutMinutes: Int?,
        hadTimeout: Bool
    ) {
        requeueUnsentConversationModeAfterSupersede(
            mode: mode,
            mergeThreads: mergeThreads,
            hadMode: hadMode
        )
        requeueUnsentTerminologyAfterSupersede(
            terminology: terminology,
            custom: terminologyCustom,
            hadTerminology: hadTerminology
        )
        requeueUnsentFeaturesAfterSupersede(show: show, summarize: summarize)
        requeueUnsentProfileAfterSupersede(
            sendName: sendName,
            sendEmail: sendEmail,
            hadProfile: hadProfile
        )
        requeueUnsentTimeoutAfterSupersede(
            timeoutMinutes: timeoutMinutes,
            hadTimeout: hadTimeout
        )
    }

    /// Snapshot and send whatever settings fields are pending, in a fixed order.
    /// Confirmed applies still update `config` for this pairing; a mid-flush
    /// generation bump stops further PATCHes so the newer tail can drain what
    /// remains (including requeued fields after a superseded failure).  When a
    /// PATCH fails, a recovery GET still refreshes `config` for display, but
    /// the matching OK flag stays false so callers do not advance dirty baselines.
    @MainActor
    private func flushPendingSettingsMutations(
        enqueuePairing: Int,
        generation: Int
    ) async -> SettingsFlushOutcome? {
        let mode = pendingConversationModeSet ? pendingConversationMode : nil
        let mergeThreads = pendingConversationMergeThreads
        let hadMode = pendingConversationModeSet
        pendingConversationModeSet = false
        pendingConversationMode = nil
        pendingConversationMergeThreads = false

        let terminology = pendingTerminologySet ? pendingTerminology : nil
        let terminologyCustom = pendingTerminologySet ? pendingTerminologyCustom : nil
        let hadTerminology = pendingTerminologySet
        pendingTerminologySet = false
        pendingTerminology = nil
        pendingTerminologyCustom = nil

        let show = pendingFeaturesShowToolCalls
        let summarize = pendingFeaturesSummarizeToolCalls
        pendingFeaturesShowToolCalls = nil
        pendingFeaturesSummarizeToolCalls = nil

        let sendName = pendingProfileHasName ? pendingProfileName : nil
        let sendEmail = pendingProfileHasEmail ? pendingProfileEmail : nil
        let hadProfile = pendingProfileHasName || pendingProfileHasEmail
        pendingProfileHasName = false
        pendingProfileHasEmail = false
        pendingProfileName = nil
        pendingProfileEmail = nil

        let timeoutMinutes = pendingRoomTurnTimeout ? pendingRoomTurnTimeoutMinutes : nil
        let hadTimeout = pendingRoomTurnTimeout
        pendingRoomTurnTimeout = false
        pendingRoomTurnTimeoutMinutes = nil

        guard hadMode || hadTerminology || show != nil || summarize != nil || hadProfile || hadTimeout else {
            return SettingsFlushOutcome(status: config)
        }
        guard let client else { return nil }

        var outcome = SettingsFlushOutcome(status: config)
        var latest = config

        func applyRecoveryConfig() async {
            if let status = try? await client.config(),
               pairingGeneration == enqueuePairing,
               settingsUpdateGeneration == generation {
                config = status
                latest = status
                outcome.status = status
            }
        }

        if hadMode, let mode {
            do {
                let updated = try await client.updateConversationMode(mode, mergeThreads: mergeThreads)
                guard pairingGeneration == enqueuePairing else {
                    return SettingsFlushOutcome(status: updated, conversationModeOK: true)
                }
                config = updated
                latest = updated
                outcome.status = updated
                outcome.conversationModeOK = true
            } catch {
                guard pairingGeneration == enqueuePairing else { return outcome }
                if settingsUpdateGeneration != generation {
                    requeueUnsentAfterSupersede(
                        mode: mode,
                        mergeThreads: mergeThreads,
                        hadMode: true,
                        terminology: terminology,
                        terminologyCustom: terminologyCustom,
                        hadTerminology: hadTerminology,
                        show: show,
                        summarize: summarize,
                        sendName: sendName,
                        sendEmail: sendEmail,
                        hadProfile: hadProfile,
                        timeoutMinutes: timeoutMinutes,
                        hadTimeout: hadTimeout
                    )
                    outcome.conversationModeOK = false
                    return outcome
                }
                recordActionError(error)
                outcome.conversationModeOK = false
                await applyRecoveryConfig()
            }
            if settingsUpdateGeneration != generation || pairingGeneration != enqueuePairing {
                requeueUnsentAfterSupersede(
                    mode: nil,
                    mergeThreads: false,
                    hadMode: false,
                    terminology: terminology,
                    terminologyCustom: terminologyCustom,
                    hadTerminology: hadTerminology,
                    show: show,
                    summarize: summarize,
                    sendName: sendName,
                    sendEmail: sendEmail,
                    hadProfile: hadProfile,
                    timeoutMinutes: timeoutMinutes,
                    hadTimeout: hadTimeout
                )
                return outcome
            }
        }

        if hadTerminology, let terminology {
            do {
                let updated = try await client.updateTerminology(terminology, custom: terminologyCustom)
                guard pairingGeneration == enqueuePairing else {
                    return SettingsFlushOutcome(status: updated, terminologyOK: true)
                }
                config = updated
                latest = updated
                outcome.status = updated
                outcome.terminologyOK = true
            } catch {
                guard pairingGeneration == enqueuePairing else { return outcome }
                if settingsUpdateGeneration != generation {
                    requeueUnsentAfterSupersede(
                        mode: nil,
                        mergeThreads: false,
                        hadMode: false,
                        terminology: terminology,
                        terminologyCustom: terminologyCustom,
                        hadTerminology: true,
                        show: show,
                        summarize: summarize,
                        sendName: sendName,
                        sendEmail: sendEmail,
                        hadProfile: hadProfile,
                        timeoutMinutes: timeoutMinutes,
                        hadTimeout: hadTimeout
                    )
                    outcome.terminologyOK = false
                    return outcome
                }
                recordActionError(error)
                outcome.terminologyOK = false
                await applyRecoveryConfig()
            }
            if settingsUpdateGeneration != generation || pairingGeneration != enqueuePairing {
                requeueUnsentAfterSupersede(
                    mode: nil,
                    mergeThreads: false,
                    hadMode: false,
                    terminology: nil,
                    terminologyCustom: nil,
                    hadTerminology: false,
                    show: show,
                    summarize: summarize,
                    sendName: sendName,
                    sendEmail: sendEmail,
                    hadProfile: hadProfile,
                    timeoutMinutes: timeoutMinutes,
                    hadTimeout: hadTimeout
                )
                return outcome
            }
        }

        if show != nil || summarize != nil {
            do {
                let updated = try await client.updateFeatures(
                    showToolCalls: show,
                    summarizeToolCalls: summarize
                )
                guard pairingGeneration == enqueuePairing else {
                    return SettingsFlushOutcome(status: updated, featuresOK: true)
                }
                config = updated
                latest = updated
                outcome.status = updated
                outcome.featuresOK = true
            } catch {
                guard pairingGeneration == enqueuePairing else { return outcome }
                if settingsUpdateGeneration != generation {
                    requeueUnsentAfterSupersede(
                        mode: nil,
                        mergeThreads: false,
                        hadMode: false,
                        terminology: nil,
                        terminologyCustom: nil,
                        hadTerminology: false,
                        show: show,
                        summarize: summarize,
                        sendName: sendName,
                        sendEmail: sendEmail,
                        hadProfile: hadProfile,
                        timeoutMinutes: timeoutMinutes,
                        hadTimeout: hadTimeout
                    )
                    outcome.featuresOK = false
                    return outcome
                }
                recordActionError(error)
                outcome.featuresOK = false
                // Keep going so a feature failure does not drop a pending
                // profile or timeout that shared this flush snapshot.
                await applyRecoveryConfig()
            }
            if settingsUpdateGeneration != generation || pairingGeneration != enqueuePairing {
                requeueUnsentAfterSupersede(
                    mode: nil,
                    mergeThreads: false,
                    hadMode: false,
                    terminology: nil,
                    terminologyCustom: nil,
                    hadTerminology: false,
                    show: nil,
                    summarize: nil,
                    sendName: sendName,
                    sendEmail: sendEmail,
                    hadProfile: hadProfile,
                    timeoutMinutes: timeoutMinutes,
                    hadTimeout: hadTimeout
                )
                return outcome
            }
        }

        if hadProfile, sendName != nil || sendEmail != nil {
            do {
                let updated = try await client.updateProfile(name: sendName, email: sendEmail)
                guard pairingGeneration == enqueuePairing else {
                    return SettingsFlushOutcome(status: updated, profileOK: true)
                }
                config = updated
                latest = updated
                outcome.status = updated
                outcome.profileOK = true
            } catch {
                guard pairingGeneration == enqueuePairing else { return outcome }
                if settingsUpdateGeneration != generation {
                    requeueUnsentAfterSupersede(
                        mode: nil,
                        mergeThreads: false,
                        hadMode: false,
                        terminology: nil,
                        terminologyCustom: nil,
                        hadTerminology: false,
                        show: nil,
                        summarize: nil,
                        sendName: sendName,
                        sendEmail: sendEmail,
                        hadProfile: true,
                        timeoutMinutes: timeoutMinutes,
                        hadTimeout: hadTimeout
                    )
                    outcome.profileOK = false
                    return outcome
                }
                recordActionError(error)
                outcome.profileOK = false
                // Continue so a pending timeout in this snapshot still sends.
                await applyRecoveryConfig()
            }
            if settingsUpdateGeneration != generation || pairingGeneration != enqueuePairing {
                requeueUnsentTimeoutAfterSupersede(
                    timeoutMinutes: timeoutMinutes,
                    hadTimeout: hadTimeout
                )
                return outcome
            }
        }

        if hadTimeout, let timeoutMinutes {
            do {
                let updated = try await client.updateRoomTurnTimeout(minutes: timeoutMinutes)
                guard pairingGeneration == enqueuePairing else {
                    return SettingsFlushOutcome(status: updated, timeoutOK: true)
                }
                config = updated
                latest = updated
                outcome.status = updated
                outcome.timeoutOK = true
            } catch {
                guard pairingGeneration == enqueuePairing else { return outcome }
                if settingsUpdateGeneration != generation {
                    requeueUnsentTimeoutAfterSupersede(
                        timeoutMinutes: timeoutMinutes,
                        hadTimeout: true
                    )
                    outcome.timeoutOK = false
                    return outcome
                }
                recordActionError(error)
                outcome.timeoutOK = false
                // Refresh display from server, but keep timeoutOK false so
                // saveRoomTimeout does not advance savedRoomTimeout.
                await applyRecoveryConfig()
            }
        }

        outcome.status = latest
        return outcome
    }

    /// Replaces the cached roster unless the harness already described a newer
    /// one: a slow fetch must not overwrite a fresher push, or the reverse.
    /// Every path that installs a roster goes through here, so one high-water
    /// mark orders them all.  An answer without a stamp (an older harness) is
    /// applied as before.
    @discardableResult
    private func applyInstances(_ fetched: [Instance], describedAt: Double?) -> Bool {
        guard instanceRoster.apply(fetched, describedAt: describedAt) else { return false }
        cachedInstances = instanceRoster.instances
        instanceDriverKinds = instanceRoster.driverKinds
        return true
    }

    func instances() async -> [Instance] {
        guard let client else { return [] }
        let generation = pairingGeneration
        let hostGeneration = notificationHostGeneration
        do {
            let list = try await client.instanceList()
            guard pairingGeneration == generation, notificationHostGeneration == hostGeneration else { return [] }
            // A fetch older than the roster already held answers with the newer one.
            return applyInstances(list.instances, describedAt: list.describedAt) ? list.instances : cachedInstances
        } catch {
            guard pairingGeneration == generation, notificationHostGeneration == hostGeneration else { return [] }
            recordActionError(error)
            return cachedInstances
        }
    }

    /// Background warm of `instanceDriverKinds` for the chat-header provider
    /// mark. Failures stay silent so merely opening the chat list does not
    /// pop the global action-error alert when the paired computer is offline
    /// or the task is cancelled. Results are dropped if pairing changed
    /// mid-flight so a signed-out warm cannot poison the next computer.
    func warmInstanceDriverKinds() async {
        guard let client else { return }
        let generation = pairingGeneration
        let hostGeneration = notificationHostGeneration
        do {
            let list = try await client.instanceList()
            guard pairingGeneration == generation, notificationHostGeneration == hostGeneration else { return }
            applyInstances(list.instances, describedAt: list.describedAt)
        } catch {
            // Quiet: connectivity / cancel while the roster is open.
        }
    }

    // MARK: - Routines

    func loadRoutines() async -> (routines: [Routine], runs: [RoutineRun]) {
        guard let client else { return ([], []) }
        do { return try await client.routines() }
        catch { recordActionError(error); return ([], []) }
    }

    func loadRoutineRunAvailability() async -> RoutineRunAvailability? {
        guard let client else { return nil }
        do {
            async let config = client.config()
            async let instances = client.instances()
            return try await RoutineRunAvailability(config: config, instances: instances)
        } catch {
            recordActionError(error)
            return nil
        }
    }

    func saveRoutine(_ input: RoutineInput, id: String?) async -> Routine? {
        guard let client else { return nil }
        do {
            if let id { return try await client.updateRoutine(id: id, input: input) }
            return try await client.createRoutine(input)
        } catch { recordActionError(error); return nil }
    }

    func setRoutineEnabled(_ routine: Routine, enabled: Bool) async -> Routine? {
        guard let client else { return nil }
        do { return try await client.setRoutineEnabled(id: routine.id, enabled: enabled) }
        catch { recordActionError(error); return nil }
    }

    func runRoutine(_ routine: Routine) async -> RoutineRun? {
        guard let client else { return nil }
        do { return try await client.runRoutine(id: routine.id) }
        catch { recordActionError(error); return nil }
    }

    func deleteRoutine(_ routine: Routine) async -> Bool {
        guard let client else { return false }
        do { try await client.deleteRoutine(id: routine.id); return true }
        catch { recordActionError(error); return false }
    }

    /// Stop a routine run that is queued, running or waiting.
    func cancelRoutineRun(_ run: RoutineRun) async -> Bool {
        guard let client else { return false }
        do { _ = try await client.cancelRoutineRun(id: run.id); return true }
        catch { recordActionError(error); return false }
    }

    /// Acknowledge one failed or missed run.  It keeps its status and error.
    func markRoutineRunSeen(_ run: RoutineRun) async -> Bool {
        guard let client else { return false }
        do { _ = try await client.markRoutineRunSeen(id: run.id); return true }
        catch { recordActionError(error); return false }
    }

    /// Acknowledge every unseen failure at once.
    func markAllRoutineRunsSeen() async -> Bool {
        guard let client else { return false }
        do { _ = try await client.markAllRoutineRunsSeen(); return true }
        catch { recordActionError(error); return false }
    }

    // MARK: - Notification navigation

    func openNotification(_ target: NotificationTarget, expectedMessageID: String? = nil) async {
        let request = ChatOpenRequest.notification(target, expectedMessageID: expectedMessageID ?? target.approvalMessageID)
        guard let (client, context) = beginChatOpen(request) else { return }
        await resolveChatOpen(request, using: client, context: context)
    }

    private func beginChatOpen(_ request: ChatOpenRequest) -> (CompanionClient, NotificationOpenContext)? {
        notificationOpenGeneration &+= 1
        notificationRetry = nil
        clearNotificationFocus()
        linkedTranscriptTarget = nil
        notificationChat = nil
        guard let client else {
            // Do not carry a stale destination into a future, unrelated
            // pairing. Only a saved connection waiting for Keychain access is
            // eligible for replay.
            if restorePending || !launchRestoreSettled {
                pendingNotification = request
                connect()
            } else {
                actionError = "Pair this phone with your computer to open that task."
            }
            return nil
        }
        pendingNotification = nil
        let context = notificationOpenContext
        notificationRetry = (request, context)
        return (client, context)
    }

    private func retryNotificationOnReadyRoute(_ route: Int) {
        guard route == chatRouteGeneration, let retry = notificationRetry,
              retry.context.route != route, isSameNotificationOpen(retry.context), let client else { return }
        let context = notificationOpenContext
        Task { [weak self] in
            guard let self, self.notificationOpenContext == context,
                  self.notificationRetry?.context == retry.context else { return }
            self.notificationRetry = nil
            // A successful hello on the same logical host permits one replay.
            // This call never installs a second retry.
            await self.resolveChatOpen(retry.request, using: client, context: context)
        }
    }

    private func resolveChatOpen(
        _ request: ChatOpenRequest, using client: CompanionClient, context: NotificationOpenContext
    ) async {
        defer {
            if notificationRetry?.context == context, Task.isCancelled || notificationOpenContext == context {
                notificationRetry = nil
            }
        }
        switch request {
        case .notification(let target, let expectedMessageID):
            await resolveNotification(target, expectedMessageID: expectedMessageID, using: client, context: context)
        case .widget(let destination, let home):
            guard !Task.isCancelled, notificationOpenContext == context, status != .unauthorized else { return }
            do {
                let deviceID = destination.needsDeviceIdentity ? try await client.liveActivityApprovalPairingId() : nil
                guard !Task.isCancelled, notificationOpenContext == context else { return }
                guard destination.matches(local: client.connection.id, authenticatedDeviceID: deviceID),
                      !home || destination == homeChat else {
                    actionError = "Open the paired computer that owns this chat or choose a new widget chat."
                    return
                }
                let link = ChatDeepLink.Request(
                    botId: destination.botID, threadId: destination.threadID, pairingID: client.connection.id
                )
                await resolveLinkedTranscript(
                    link, using: client, context: context, widget: destination, fromHome: home
                )
            } catch {
                if !Task.isCancelled, notificationOpenContext == context { recordActionError(error) }
            }
        case .link(let botId, let threadId):
            let link = ChatDeepLink.Request(botId: botId, threadId: threadId, pairingID: client.connection.id)
            await resolveLinkedTranscript(link, using: client, context: context)
        }
    }

    private func resolveNotification(
        _ target: NotificationTarget, expectedMessageID: String?,
        using client: CompanionClient, context: NotificationOpenContext
    ) async {
        let wantsExactCard = target.requestId != nil && (target.kind == "approval" || target.kind == "question")
        func isCurrent() -> Bool {
            !Task.isCancelled && notificationOpenContext == context
        }
        guard isCurrent() else { return }
        func ownsTarget(_ bot: Bot) -> Bool {
            bot.threadId == target.threadId || bot.tasks?.contains(where: { $0.threadId == target.threadId }) == true
        }
        do {
            if let pairing = target.approvalPairing {
                let matches: Bool
                switch pairing {
                case .local(let savedID):
                    matches = client.connection.id.utf8.elementsEqual(savedID.utf8)
                case .remote(let deviceID):
                    if wantsExactCard, let scope = macApprovalLinkScope, let saved = connection,
                       let server = saved.bridgeConnection, let token, let bridgeToken {
                        let match = await CompanionClient.approvalOpenRoute(deviceID: deviceID, among: [
                            CompanionClient(connection: saved, token: token),
                            CompanionClient(connection: server, token: bridgeToken),
                        ])
                        guard isCurrent(), isCurrentMacApprovalLink(scope) else { return }
                        guard let match else {
                            actionError = "Couldn’t verify which paired computer sent this request."
                            return
                        }
                        // Only an explicit Open can move the displayed host. Keep
                        // the saved placement policy and never switch a bot's task.
                        if match.connection.id != client.connection.id {
                            guard let endpoint = match.connection.activeEndpoint,
                                  let next = makeClient(dialing: endpoint),
                                  next.connection.id == match.connection.id,
                                  next.connection.baseURL == match.connection.baseURL else {
                                actionError = "That computer is no longer available on its paired address."
                                return
                            }
                            rotation = CandidateRotation(endpoints: [endpoint] + saved.syncEndpoints.filter { $0.url != endpoint.url })
                            self.client = next
                            restartStream()
                            connect()
                            let nextContext = notificationOpenContext
                            notificationRetry = (.notification(target, expectedMessageID: expectedMessageID), nextContext)
                            defer {
                                if notificationRetry?.context == nextContext { notificationRetry = nil }
                            }
                            let link = ChatDeepLink.Request(botId: target.botId, threadId: target.threadId, pairingID: next.connection.id)
                            await resolveLinkedTranscript(
                                link, using: match, context: nextContext, approval: target, expectedMessageID: expectedMessageID
                            )
                            return
                        }
                    }
                    let authenticated = try await client.liveActivityApprovalPairingId()
                    matches = authenticated?.utf8.elementsEqual(deviceID.utf8) == true
                }
                guard isCurrent() else { return }
                guard matches else {
                    actionError = "Open the pairing that sent this request to see its conversation."
                    return
                }
                let link = ChatDeepLink.Request(botId: target.botId, threadId: target.threadId, pairingID: client.connection.id)
                await resolveLinkedTranscript(
                    link, using: client, context: context, approval: target, expectedMessageID: expectedMessageID
                )
                return
            }
            var bot = state.bot(target.botId)
            let roomIsKnown = state.rooms.contains { $0.threadId == target.threadId }
            if !roomIsKnown, bot == nil || (wantsExactCard && bot.map(ownsTarget) != true) {
                if case .pairingChanged = try await hydrateSnapshot(using: client) { return }
                guard isCurrent() else { return }
                bot = state.bot(target.botId)
            }
            // A room's approval/question notification carries the asker bot
            // with the ROOM's thread id — open the room rather than asking
            // the bot to switch to a thread it does not own (a 404).
            let chat: Chat
            if let room = state.rooms.first(where: { $0.threadId == target.threadId }) {
                chat = .room(room)
            } else {
                guard var selected = bot else {
                    throw APIError.status(code: 404, message: "That bot no longer exists.")
                }
                if target.requiresTaskSwitch(activeThreadId: selected.threadId),
                   !wantsExactCard || ownsTarget(selected) {
                    do {
                        let switched = try await client.switchTask(botId: selected.id, threadId: target.threadId)
                        guard isCurrent() else { return }
                        if switched.id == selected.id, switched.threadId == target.threadId {
                            selected = switched
                            state.apply(.bot(switched))
                        }
                    } catch {
                        // A stale task can still open the bot's current chat.
                        // Don't search for the notification card in that chat.
                        guard isCurrent() else { return }
                    }
                }
                chat = .bot(selected)
            }

            func exactCard() -> String? {
                let activeLeafID: String?
                switch chat {
                case .bot(let bot):
                    guard let current = state.bot(bot.id), current.threadId == chat.threadId else { return nil }
                    activeLeafID = current.activeLeafId
                case .room(let room):
                    guard state.rooms.contains(where: { $0.id == room.id && $0.threadId == chat.threadId })
                    else { return nil }
                    activeLeafID = nil
                }
                return target.pendingCardMessageID(in: state, resolvedThreadID: chat.threadId, activeLeafID: activeLeafID)
            }
            guard isCurrent() else { return }
            notificationRetry = nil
            notificationChat = chat
            var messageID = exactCard()
            if messageID == nil, wantsExactCard, chat.threadId == target.threadId,
               let requestID = target.requestId {
                // Cold hydration keeps a one-message preview. Fetch just the
                // newest page for the resolved thread if we haven't seen the card.
                let heldMessages = state.transcript(forThread: chat.threadId)
                guard !heldMessages.contains(where: { $0.card?.requestId == requestID }) else { return }
                let page = try? await client.messages(threadId: chat.threadId)
                guard isCurrent(),
                      notificationChat == chat || NotificationCoordinator.shared.viewingThreadId == chat.threadId
                else { return }
                if let page, state.transcript(forThread: chat.threadId) == heldMessages {
                    state.merge(page, intoThread: chat.threadId)
                }
                messageID = exactCard()
            }
            guard isCurrent() else { return }
            if let messageID {
                notificationFocusedMessageID = messageID
                searchFocusedTarget = nil
                focusedMessageId = messageID
            }
        } catch {
            if isCurrent() { recordActionError(error) }
        }
    }

    private func clearNotificationFocus() {
        if let anchor = notificationFocusedMessageID, focusedMessageId == anchor {
            focusedMessageId = nil
        }
        notificationFocusedMessageID = nil
    }

    func consumeNotificationChat() -> Chat? {
        guard let chat = notificationChat else { return nil }
        defer {
            notificationChat = nil
            linkedTranscriptTarget = nil
        }
        if let target = linkedTranscriptTarget {
            guard isCurrentTranscript(target) else {
                actionError = "That conversation is no longer available on this paired host."
                return nil
            }
            if case .bot(let id) = target.owner,
               let bot = state.bot(id),
               (state.viewingThreadId(forBotId: id) ?? bot.threadId) != target.threadID {
                actionError = "That conversation is no longer available on this paired host."
                return nil
            }
        }
        return chat
    }

    /// A chat URL or Live Activity tap opens a transcript on the pairing that
    /// received it. Explicit task switches and approval actions have their own routes.
    func openChat(botId: String, threadId: String) {
        let request = ChatOpenRequest.link(botId: botId, threadId: threadId)
        guard let (client, context) = beginChatOpen(request) else { return }
        Task { await resolveChatOpen(request, using: client, context: context) }
    }

    private func resolveLinkedTranscript(
        _ link: ChatDeepLink.Request, using client: CompanionClient, context: NotificationOpenContext,
        approval: NotificationTarget? = nil, expectedMessageID: String? = nil,
        widget: WidgetChatDestination? = nil, fromHome: Bool = false
    ) async {
        guard !Task.isCancelled, notificationOpenContext == context, let route = transcriptRoute else { return }
        func isCurrent() -> Bool {
            notificationOpenContext == context && isCurrentTranscriptRoute(route)
        }
        func destination() -> ChatDeepLink.Request.Destination? {
            guard transcriptExportRosterAuthority == route.authority,
                  let found = link.resolve(in: state, pairingID: transcriptPairingID) else { return nil }
            if let widget {
                guard status != .unauthorized, !fromHome || homeChat == widget,
                      case .bot(let bot) = found, widget.owns(bot) else { return nil }
            }
            if let approval {
                switch found {
                case .bot(let bot):
                    guard bot.id.utf8.elementsEqual(approval.botId.utf8),
                          bot.threadId.utf8.elementsEqual(link.threadId.utf8)
                            || bot.tasks?.contains(where: { $0.threadId.utf8.elementsEqual(link.threadId.utf8) }) == true
                    else { return nil }
                case .room(let room):
                    guard room.threadId.utf8.elementsEqual(link.threadId.utf8),
                          room.memberIds.contains(where: { $0.utf8.elementsEqual(approval.botId.utf8) })
                    else { return nil }
                }
            }
            return found
        }
        func unavailable() {
            actionError = "That conversation is no longer available on this paired host."
        }

        do {
            if destination() == nil {
                if case .pairingChanged = try await hydrateSnapshot(using: client) { return }
            }
            guard isCurrent() else { return }
            guard let found = destination() else {
                unavailable()
                return
            }
            let page: ThreadPage?
            if approval != nil {
                page = try await client.messages(threadId: link.threadId, limit: 200)
            } else if case .bot(let bot) = found, bot.threadId != link.threadId {
                page = try await client.messages(threadId: link.threadId)
            } else {
                page = nil
            }
            // A roster update can remove the task or change the execution
            // thread while the conversation page is in flight.
            guard isCurrent() else { return }
            guard (approval == nil && widget == nil) || destination() != nil,
                  let current = link.open(in: &state, pairingID: transcriptPairingID, retainedPage: page) else {
                unavailable()
                return
            }
            let chat: Chat
            switch current {
            case .bot(let bot):
                chat = .bot(bot)
            case .room(let room):
                chat = .room(room)
                if approval != nil, let page {
                    state.threadTranscriptLoaded(threadId: link.threadId, messages: page.messages, hasMore: page.hasMore)
                }
            }
            guard let target = transcriptTarget(for: chat, threadID: link.threadId) else {
                unavailable()
                return
            }
            notificationRetry = nil
            linkedTranscriptTarget = target
            notificationChat = chat
            if let approval, let page {
                let transcript: ChatDeepLink.ApprovalTranscript
                let requiresSender: Bool
                switch chat {
                case .bot(let bot):
                    requiresSender = false
                    if state.conversationBranchesSupported {
                        // The roster leaf is for the running thread only. Retained
                        // threads have no authenticated branch pointer in this API.
                        let isActive = bot.threadId.utf8.elementsEqual(link.threadId.utf8)
                        transcript = .activeBranch(leafID: isActive ? bot.activeLeafId : nil)
                    } else {
                        transcript = .chronological
                    }
                case .room:
                    requiresSender = true
                    transcript = .chronological
                }
                guard let messageID = ChatDeepLink.pendingApprovalMessageID(
                    for: approval, expectedMessageID: expectedMessageID, messages: page.messages,
                    transcript: transcript, requiresSender: requiresSender
                ) else {
                    actionError = "That request is no longer available to focus in this conversation."
                    return
                }
                notificationFocusedMessageID = messageID
                focusedMessageId = messageID
            }
        } catch APIError.status(code: 404, message: _) {
            if isCurrent() { unavailable() }
        } catch {
            if isCurrent() { recordActionError(error) }
        }
    }

    func react(to message: Message, in threadId: String, emoji: String) async {
        guard let client else { return }
        do {
            let patched = try await client.toggleReaction(threadId: threadId, messageId: message.id, emoji: emoji)
            state.apply(.messagePatch(threadId: threadId, message: patched))
        } catch { recordActionError(error) }
    }

    struct HostedReplyDestination: Identifiable {
        let reply: HostedMessageReply
        fileprivate let transcript: TranscriptTarget
        fileprivate let routeGeneration: Int
        var id: String { reply.id }
    }

    struct HostedReplyControls {
        fileprivate let index: HostedMessageReply.Index
        fileprivate let transcript: TranscriptTarget
        fileprivate let routeGeneration: Int

        func destination(for message: Message) -> HostedReplyDestination? {
            guard let reply = index.target(for: message) else { return nil }
            return HostedReplyDestination(reply: reply, transcript: transcript, routeGeneration: routeGeneration)
        }
    }

    func hostedReplyControls(in transcript: TranscriptTarget) -> HostedReplyControls? {
        if let room = hostedReplyRoom(in: transcript) {
            return HostedReplyControls(index: HostedMessageReply.Index(room: room, state: state),
                                       transcript: transcript, routeGeneration: chatRouteGeneration)
        }
        guard let bot = hostedReplyBot(in: transcript), canWriteHostedReply(to: bot) else { return nil }
        return HostedReplyControls(
            index: HostedMessageReply.Index(bot: bot, state: state),
            transcript: transcript,
            routeGeneration: chatRouteGeneration
        )
    }

    func isCurrentHostedReply(_ destination: HostedReplyDestination) -> Bool {
        if destination.reply.roomID != nil {
            guard chatRouteGeneration == destination.routeGeneration,
                  let room = hostedReplyRoom(in: destination.transcript) else { return false }
            return destination.reply.isCurrent(room: room, state: state)
        }
        guard chatRouteGeneration == destination.routeGeneration,
              let bot = hostedReplyBot(in: destination.transcript), canWriteHostedReply(to: bot) else { return false }
        return destination.reply.isCurrent(bot: bot, state: state)
    }

    func sendHostedReply(_ text: String, to destination: HostedReplyDestination, requestID: String) async throws {
        try Task.checkCancellation()
        if destination.reply.roomID != nil {
            guard chatRouteGeneration == destination.routeGeneration, let client,
                  let room = hostedReplyRoom(in: destination.transcript) else {
                throw APIError.status(code: 409, message: nil)
            }
            if destination.reply.wasAccepted(room: room, state: state, requestID: requestID, text: text) { return }
            try destination.reply.requireSendable(room: room, state: state, canWrite: room.supportsScopedRoomReplies == true)
            _ = try await client.sendReply(text: text, to: destination.reply, requestID: requestID)
            return
        }
        guard chatRouteGeneration == destination.routeGeneration, let client,
              let bot = hostedReplyBot(in: destination.transcript) else {
            throw APIError.status(code: 409, message: nil)
        }
        if destination.reply.wasAccepted(bot: bot, state: state, requestID: requestID, text: text) { return }
        try destination.reply.requireSendable(bot: bot, state: state, canWrite: canWriteHostedReply(to: bot))
        _ = try await client.sendReply(text: text, to: destination.reply, requestID: requestID)
    }

    private func isCurrentHostedReplyRoute(_ transcript: TranscriptTarget) -> Bool {
        status == .live && nativeChatTextOnly == false && isCurrentTranscriptRoute(transcript.route)
            && transcript.route.authority == transcriptExportRosterAuthority
            && client?.connection.id.utf8.elementsEqual(transcript.route.authority.pairing.id.utf8) == true
    }

    private func hostedReplyRoom(in transcript: TranscriptTarget) -> Room? {
        guard isCurrentHostedReplyRoute(transcript), case let .room(id) = transcript.owner,
              let room = state.room(forThread: transcript.threadID), room.id.utf8.elementsEqual(id.utf8),
              room.threadId.utf8.elementsEqual(transcript.threadID.utf8) else { return nil }
        return room
    }

    private func hostedReplyBot(in transcript: TranscriptTarget) -> Bot? {
        guard isCurrentHostedReplyRoute(transcript), case let .bot(botID) = transcript.owner,
              let bot = state.bots.first(where: { $0.id.utf8.elementsEqual(botID.utf8) }),
              bot.threadId.utf8.elementsEqual(transcript.threadID.utf8),
              state.viewingThreadId(forBotId: botID) == nil else { return nil }
        return bot
    }

    private func canWriteHostedReply(to bot: Bot) -> Bool {
        bot.supportsScopedReplies == true && bot.hidden != true && !bot.isOff
            && bot.tasks?.contains(where: {
                $0.threadId.utf8.elementsEqual(bot.threadId.utf8) && $0.archivedAt != nil
            }) != true && state.isConversationActionIdle(for: bot)
    }

    struct ConversationActionTarget: Hashable {
        let transcript: TranscriptTarget
        let leafID: String?
        let scoped: Bool
    }

    struct ConversationActionControls {
        let target: ConversationActionTarget
        let branch: ScopedConversationActions.Branch?
        let isOff: Bool
    }

    static let staleConversationAction = APIError.transport(
        "The conversation changed.\u{00A0} Open the message again to make this change."
    )

    enum ConversationAction: Equatable {
        case edit(messageID: String, originalText: String, text: String)
        case rerun(ScopedConversationActions.Action)
        case version(sourceID: String, destinationID: String)

        static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case let (.edit(leftID, leftOriginal, leftText), .edit(rightID, rightOriginal, rightText)):
                return leftID == rightID && leftOriginal.utf8.elementsEqual(rightOriginal.utf8)
                    && leftText.utf8.elementsEqual(rightText.utf8)
            case let (.rerun(left), .rerun(right)):
                return left == right
            case let (.version(leftSource, leftDestination), .version(rightSource, rightDestination)):
                return leftSource == rightSource && leftDestination == rightDestination
            default:
                return false
            }
        }
    }

    func conversationActionControls(in transcript: TranscriptTarget) -> ConversationActionControls? {
        // The host marks turn activity before dispatching the provider.
        // Gate before projecting the branch so no token rebuilds its controls.
        guard let bot = conversationActionBot(in: transcript),
              state.isConversationActionIdle(for: bot) else { return nil }
        let target = ConversationActionTarget(
            transcript: transcript, leafID: bot.activeLeafId, scoped: bot.supportsScopedConversationActions == true
        )
        return ConversationActionControls(target: target, branch: scopedConversationBranch(for: target), isOff: bot.isOff)
    }

    func isCurrentConversationActionTarget(_ target: ConversationActionTarget) -> Bool {
        guard let bot = conversationActionBot(in: target.transcript) else { return false }
        return bot.activeLeafId == target.leafID && (bot.supportsScopedConversationActions == true) == target.scoped
    }

    private func conversationActionBot(in transcript: TranscriptTarget) -> Bot? {
        guard status == .live, nativeChatTextOnly == false, state.conversationBranchesSupported,
              isCurrentTranscript(transcript), transcript.route.authority == transcriptExportRosterAuthority,
              case let .bot(botID) = transcript.owner,
              let bot = state.bots.first(where: { $0.id.utf8.elementsEqual(botID.utf8) }),
              bot.threadId.utf8.elementsEqual(transcript.threadID.utf8), bot.hidden != true,
              bot.supportsScopedConversationActions != false,
              state.viewingThreadId(forBotId: botID) == nil,
              !(bot.tasks ?? []).contains(where: { $0.threadId == transcript.threadID && $0.archivedAt != nil })
        else { return nil }
        return bot
    }

    private func scopedConversationBranch(for target: ConversationActionTarget) -> ScopedConversationActions.Branch? {
        guard target.scoped, let leaf = target.leafID,
              let visible = state.confirmedVisibleTranscript(forThread: target.transcript.threadID, activeLeafId: leaf)
        else { return nil }
        return ScopedConversationActions.Branch(visible: visible, expectedLeafID: leaf)
    }

    func runConversationAction(_ action: ConversationAction, in target: ConversationActionTarget, requestID: UUID) async throws {
        let unavailable = Self.staleConversationAction
        let transcript = target.transcript
        let threadID = transcript.threadID
        guard let bot = conversationActionBot(in: transcript), bot.activeLeafId == target.leafID,
              (bot.supportsScopedConversationActions == true) == target.scoped, let client else { throw unavailable }
        guard state.isConversationActionIdle(for: bot)
        else { throw APIError.transport("Wait for the current turn to finish.") }
        let visible = state.confirmedVisibleTranscript(forThread: threadID, activeLeafId: target.leafID) ?? []
        let branch = scopedConversationBranch(for: target)

        do {
            switch action {
            case let .edit(messageID, originalText, text):
                guard ScopedConversationActions.isID(messageID),
                      let row = visible.first(where: { $0.id == messageID }),
                      row.text?.utf8.elementsEqual(originalText.utf8) == true,
                      !bot.isOff, !ScopedConversationActions.hasAttachmentPayload(row) else { throw unavailable }
                if target.scoped {
                    guard let leaf = target.leafID, let edit = branch?.edit(messageID) else { throw unavailable }
                    _ = try await client.runScopedConversationAction(
                        edit, botID: bot.id, threadID: threadID, expectedLeafID: leaf, requestID: requestID, text: text
                    )
                } else {
                    guard Self.offersLegacyConversationEdit(row) else { throw unavailable }
                    try await client.edit(botId: bot.id, messageId: messageID, text: text)
                }
            case let .rerun(rerun):
                guard rerun.kind != .edit, !bot.isOff, let leaf = target.leafID, branch?.contains(rerun) == true
                else { throw unavailable }
                _ = try await client.runScopedConversationAction(
                    rerun, botID: bot.id, threadID: threadID, expectedLeafID: leaf, requestID: requestID
                )
            case let .version(sourceID, destinationID):
                guard ScopedConversationActions.isID(destinationID), sourceID != destinationID,
                      let source = visible.first(where: { $0.id == sourceID }),
                      let destination = state.versions(of: source, inThread: threadID).first(where: { $0.id == destinationID })
                else { throw unavailable }
                if target.scoped {
                    guard let leaf = target.leafID, branch?.canSwitchVersion(from: sourceID, to: destination) == true
                    else { throw unavailable }
                    // The ordered stream owns branch projection. A receipt can
                    // arrive after a newer stream frame or before its messages.
                    _ = try await client.setScopedActiveBranch(
                        botID: bot.id, threadID: threadID, expectedLeafID: leaf, messageID: destinationID, requestID: requestID
                    )
                } else {
                    let leaf = try await client.setActiveBranch(botId: bot.id, messageId: destinationID)
                    if let current = conversationActionBot(in: transcript), current.activeLeafId == target.leafID,
                       current.supportsScopedConversationActions == nil {
                        state.apply(.thread(threadId: threadID, activeLeafId: leaf))
                    }
                }
            }
            guard conversationActionBot(in: transcript) != nil else { throw CancellationError() }
        } catch let error as APIError where error.isUnauthorized {
            if conversationActionBot(in: transcript) != nil { status = .unauthorized }
            throw error
        }
    }

    static func offersLegacyConversationEdit(_ message: Message) -> Bool {
        (message.role == .user || (message.role == .system && message.automationSource == "delegation"))
            && message.kind == .text && message.queued != true && message.queueId != message.id
            && !ScopedConversationActions.hasAttachmentPayload(message)
            && WebhookMessageView.parse(message.text) == nil && ImessageMessageView.parse(message.text) == nil
    }

    struct TranscriptExportRoute: Equatable {
        fileprivate let route: TranscriptRoute
    }

    var transcriptExportRoute: TranscriptExportRoute? {
        // A host change can leave the previous host's roster on screen
        // while the new host connects, even when their thread IDs overlap.
        guard let route = transcriptRoute, transcriptExportRosterAuthority == route.authority else { return nil }
        return TranscriptExportRoute(route: route)
    }

    func canExportTranscript(threadId: String, route: TranscriptExportRoute) -> Bool {
        guard !Task.isCancelled, transcriptExportRoute == route else { return false }
        return state.bots.contains { bot in
            bot.threadId.utf8.elementsEqual(threadId.utf8) ||
                bot.tasks?.contains { $0.threadId.utf8.elementsEqual(threadId.utf8) } == true
        } || state.rooms.contains { $0.threadId.utf8.elementsEqual(threadId.utf8) }
    }

    func export(threadId: String, format: String, route: TranscriptExportRoute) async -> URL? {
        guard let client, canExportTranscript(threadId: threadId, route: route) else { return nil }
        do {
            let exported = try await client.export(threadId: threadId, format: format)
            guard canExportTranscript(threadId: threadId, route: route) else { return nil }
            let url = try await Self.writeTranscriptExport(exported, format: format)
            guard canExportTranscript(threadId: threadId, route: route) else {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                return nil
            }
            return url
        } catch {
            if canExportTranscript(threadId: threadId, route: route) { recordActionError(error) }
            return nil
        }
    }

    @concurrent private nonisolated static func writeTranscriptExport(_ export: TranscriptExport, format: String) async throws -> URL {
        try Task.checkCancellation()
        let suggestedName = (export.filename as NSString).lastPathComponent
        let defaultName = format == "json" ? "Conversation.json" : "Conversation.md"
        let name = ["", ".", "..", "/"].contains(suggestedName) ? defaultName : suggestedName
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let url = directory.appendingPathComponent(name)
        do {
            try export.data.write(to: url, options: .atomic)
            try Task.checkCancellation()
            return url
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    // MARK: - Background jobs

    /// Read every conversation's jobs and replace what the phone holds.
    ///
    /// Silent on failure: an older harness or sidecar has no jobs route, and
    /// then the pill simply never appears.  A pairing that changed while the
    /// request was out keeps the answer out of the new pairing's state.
    func loadJobs() async {
        guard let client else { return }
        let generation = pairingGeneration
        do {
            let jobs = try await client.jobs()
            guard pairingGeneration == generation else { return }
            state.hydrateJobs(jobs)
        } catch {
            return
        }
    }

    /// One job's newest output.  Throws, so the sheet can say what failed in
    /// place rather than raising an alert over the screen.
    func readJobOutput(_ jobId: String) async throws -> JobOutputResponse {
        guard let client else { throw APIError.transport("This iPhone is not connected to a computer.") }
        return try await client.jobOutput(id: jobId)
    }

    /// The owner's Stop for one job.  The next `jobs` frame shows it
    /// stopping, then stopped; this only reports whether the request went in.
    @discardableResult
    func stopJob(_ jobId: String) async -> Bool {
        guard let client else { return false }
        do {
            try await client.stopJob(id: jobId)
            return true
        } catch {
            recordActionError(error)
            return false
        }
    }

    /// Stop every running job of one conversation.
    @discardableResult
    func stopAllJobs(threadId: String) async -> Bool {
        guard let client else { return false }
        do {
            try await client.stopAllJobs(threadId: threadId)
            return true
        } catch {
            recordActionError(error)
            return false
        }
    }

    // MARK: - Usage and cost

    /// Quota windows, rolling spend and held engines.  `nil` on any failure,
    /// and never an alert: the screen polls this, and a computer that is
    /// asleep should not raise an alert every half minute.
    func loadQuotas() async -> QuotasSnapshot? {
        guard let client else { return nil }
        return try? await client.quotas()
    }

    func loadSpeechUsage() async -> SpeechUsage? {
        guard let client else { return nil }
        return try? await client.speechUsage()
    }

    // MARK: - Shared memory

    /// Refresh the shared-memory status.  Informational, like push health: a
    /// failure keeps the last answer so a transient blip never blanks the row.
    func refreshSharedMemoryStatus() async {
        guard let client else { return }
        let generation = pairingGeneration
        do {
            let fetched = try await client.sharedMemoryStatus()
            guard pairingGeneration == generation else { return }
            sharedMemoryStatus = fetched
            sharedMemoryNotReported = false
        } catch let error as APIError where error.isNotFound {
            guard pairingGeneration == generation else { return }
            sharedMemoryStatus = nil
            sharedMemoryNotReported = true
        } catch {
            return
        }
    }

    // MARK: - Skills

    func loadBotSkills(botId: String) async throws -> SkillsResponse {
        guard let client else { throw APIError.transport("This iPhone is not connected to a computer.") }
        return try await client.botSkills(botId: botId)
    }

    func loadSkillText(botId: String, name: String) async throws -> String {
        guard let client else { throw APIError.transport("This iPhone is not connected to a computer.") }
        return try await client.skillText(botId: botId, name: name)
    }

    func setSkillEnabled(botId: String, name: String, enabled: Bool) async throws -> SkillListing {
        guard let client else { throw APIError.transport("This iPhone is not connected to a computer.") }
        return try await client.setSkillEnabled(botId: botId, name: name, enabled: enabled)
    }

    // MARK: - Connected apps

    func loadConnectorCatalog() async -> ConnectorCatalog? {
        guard let client else { return nil }
        do { return try await client.connectorCatalog() }
        catch { recordActionError(error); return nil }
    }

    func loadAllConnectorStatuses() async -> ConnectorStatuses? {
        guard let client else { return nil }
        do { return try await client.allConnectorStatuses() }
        catch { recordActionError(error); return nil }
    }

    func authorizeConnector(_ slug: String, alias: String?) async -> URL? {
        guard let client else { return nil }
        do { return try await client.authorizeConnector(slug: slug, alias: alias) }
        catch { recordActionError(error); return nil }
    }

    /// Detach one connected account.  Returns whether it went through, so the
    /// caller can refresh only on success and leave the row alone otherwise.
    func removeConnectorAccount(_ slug: String, accountId: String) async -> Bool {
        guard let client else { return false }
        do {
            try await client.removeConnectorAccount(slug: slug, accountId: accountId)
            return true
        } catch {
            recordActionError(error)
            return false
        }
    }

    func refreshNotificationAuthorization() async {
        // Before reading the status: an install authorized before the app
        // asked for `.timeSensitive` needs the added option requested once,
        // and the request cannot lower a grant it already holds.
        await NotificationCoordinator.shared.requestTimeSensitiveIfNeeded()
        notificationAuthorization = await NotificationCoordinator.shared.authorizationStatus()
        notificationAuthorizationResolved = true
        registerForRemoteNotificationsIfAllowed()
    }

    // MARK: - Mac update

    /// Fetch the paired Mac's update status once, without asking it to look
    /// again.  The card calls this on appear; after that, live `update.status`
    /// events keep `state.macUpdateStatus` current on their own.
    ///
    /// A failure here deliberately never reaches `actionError`, the same way
    /// `checkForMacUpdate()` below does not.  Nobody asked for this fetch:
    /// the card is shown for any paired phone, connected or not, so a Mac
    /// that is merely asleep — or running a BotFleet that predates these
    /// routes, which answers `no route: GET /api/update/status` verbatim —
    /// would otherwise throw "Something went wrong" over Settings carrying
    /// raw developer text.  The card already has the right answer inline:
    /// `nil` back here with `state.macUpdateStatus` still empty is what
    /// raises its `loadFailed` -> "Mac Update not available" row, which says
    /// the same thing in the user's language and offers Retry.  The poll
    /// below depends on this too — the window it exists to cover is exactly
    /// the window in which this GET fails, every five seconds.
    @discardableResult
    func loadMacUpdateStatus() async -> MacUpdateStatus? {
        guard supportsMacHostControls, let client, let route = transcriptRoute else { return nil }
        do {
            let status = try await client.updateStatus()
            guard isCurrentTranscriptRoute(route), supportsMacHostControls else { return nil }
            state.apply(.updateStatus(status))
            pollMacUpdateWhileRunning()
            return status
        } catch {
            return nil
        }
    }

    /// The Check button: ask the harness to look again right now.
    ///
    /// A check the harness could not complete still answers with a status —
    /// the installed build and the capabilities are current, only the
    /// comparison is missing — so that status is folded in exactly like a
    /// successful one, carrying `checkError` for the card to render in place
    /// of the answer it does not have.  It deliberately does not go to
    /// `actionError`: an unreachable update source is an ordinary thing for
    /// a laptop to report, and the card says so inline rather than throwing
    /// an alert over the screen, the same as a refused run.
    @discardableResult
    func checkForMacUpdate() async -> MacUpdateStatus? {
        guard supportsMacHostControls, let client, let route = transcriptRoute else { return nil }
        do {
            let status = try await client.checkForUpdates()
            guard isCurrentTranscriptRoute(route), supportsMacHostControls else { return nil }
            state.apply(.updateStatus(status))
            pollMacUpdateWhileRunning()
            return status
        } catch let failure as MacUpdateCheckFailure {
            guard isCurrentTranscriptRoute(route), supportsMacHostControls else { return nil }
            state.apply(.updateStatus(failure.status))
            pollMacUpdateWhileRunning()
            return failure.status
        } catch {
            if isCurrentTranscriptRoute(route), supportsMacHostControls { recordActionError(error) }
            return nil
        }
    }

    /// Start the install.  Returns the harness's own reason when it refused
    /// (a run already in progress, or one of `capabilities.reasons`) so the
    /// card can show that sentence inline — `nil` on success, and also on
    /// any other failure, which already went to `actionError` above.
    /// Everything after a successful start arrives as `update.status` events
    /// into `state`, which is what the card actually renders progress from;
    /// both outcomes fold their own copy of `status` in immediately so the
    /// card never has to wait on that stream (or a follow-up GET) just to
    /// know why a refusal happened.
    @discardableResult
    func runMacUpdate() async -> String? {
        guard supportsMacHostControls, let client, let route = transcriptRoute else { return nil }
        do {
            let started = try await client.runUpdate()
            guard isCurrentTranscriptRoute(route), supportsMacHostControls else { return nil }
            state.apply(.updateStatus(started.status))
            pollMacUpdateWhileRunning()
            return nil
        } catch let refusal as MacUpdateRunRefusal {
            guard isCurrentTranscriptRoute(route), supportsMacHostControls else { return nil }
            state.apply(.updateStatus(refusal.status))
            pollMacUpdateWhileRunning()
            return refusal.message
        } catch {
            if isCurrentTranscriptRoute(route), supportsMacHostControls { recordActionError(error) }
            return nil
        }
    }

    /// Keeps `state.macUpdateStatus` moving while a run is in progress, on a
    /// plain interval — no-op if a poll is already running or nothing is.
    /// The updater's restart drops the event stream along with whatever
    /// frame would have said the run finished (the reconnect handler above
    /// asks once on its own for exactly that reason), and a phone that never
    /// backgrounds during the restart may see no reconnect at all to hang
    /// that ask off of.  Five seconds is short enough that a Settings screen
    /// left open does not read as stuck, and cheap enough that polling a
    /// GET for the couple of minutes an install takes costs nothing worth
    /// avoiding.
    ///
    /// Failures back that cadence off (`macUpdatePollBackoff`) and, after
    /// `macUpdateGiveUpAfterSilence` of unbroken silence, end the loop with
    /// `macUpdateContactLost` set — the only other exit is a status whose
    /// `running` is nil, and only the unreachable harness can send one of
    /// those, so a Mac that never comes back would otherwise be polled for
    /// the rest of the foreground session.  Each attempt is quiet by
    /// construction: `loadMacUpdateStatus()` raises no alert, which matters
    /// most here, where failing is the expected case.
    private func pollMacUpdateWhileRunning() {
        // Reaching here at all means a status was just folded in, from a
        // fetch or from an `update.status` frame — whatever the poll may
        // have given up on before, contact is current again.
        macUpdateContactLost = false
        guard macUpdatePollTask == nil, state.macUpdateStatus?.running != nil else { return }
        macUpdatePollTask = Task { [weak self] in
            var consecutiveFailures = 0
            var silentSince: Date?
            var gaveUp = false
            while let self, !Task.isCancelled, self.state.macUpdateStatus?.running != nil {
                let backoff = Session.macUpdatePollBackoff[
                    min(consecutiveFailures, Session.macUpdatePollBackoff.count - 1)
                ]
                try? await Task.sleep(for: .seconds(backoff))
                guard !Task.isCancelled else { break }
                if await self.loadMacUpdateStatus() == nil {
                    let since = silentSince ?? Date()
                    silentSince = since
                    consecutiveFailures += 1
                    if Date().timeIntervalSince(since) >= Session.macUpdateGiveUpAfterSilence {
                        gaveUp = true
                        break
                    }
                } else {
                    silentSince = nil
                    consecutiveFailures = 0
                }
            }
            guard let self else { return }
            // A cancelled poll is not a Mac that stopped answering, and
            // `signOut()` / `disconnect()` have already cleared both the
            // handle and the flag by the time this resumes from its last
            // `await` — so leave their work alone rather than racing it back
            // to "lost contact" (or clearing a handle that now belongs to a
            // poll armed after the reconnect).
            guard !Task.isCancelled else { return }
            // Only a give-up with a run still outstanding is worth saying
            // anything about: the other exit — the run finished — has
            // nothing left to report.
            if gaveUp, self.state.macUpdateStatus?.running != nil {
                self.macUpdateContactLost = true
            }
            self.macUpdatePollTask = nil
        }
    }

    func enableNotifications() async {
        if notificationAuthorization == .denied {
            if let url = URL(string: UIApplication.openSettingsURLString) {
                await UIApplication.shared.open(url)
            }
            return
        }
        _ = await NotificationCoordinator.shared.requestAuthorization()
        await refreshNotificationAuthorization()
        NotificationCoordinator.shared.setBadge(state.unreadCount)
    }

    /// APNs registration is what lets a killed app wake.  Local alerts still
    /// work without it; the token is posted to the sidecar, not sent from here.
    func registerForRemoteNotificationsIfAllowed() {
        switch notificationAuthorization {
        case .authorized, .provisional, .ephemeral:
            UIApplication.shared.registerForRemoteNotifications()
        default:
            break
        }
    }

    var notificationStatusText: String {
        switch notificationAuthorization {
        case .authorized: return "On"
        case .provisional: return "Quietly on"
        case .ephemeral: return "Temporarily on"
        case .denied: return "Off in Settings"
        case .notDetermined: return "Not enabled"
        @unknown default: return "Unknown"
        }
    }

    /// Returns whether the body got all the way through.  Almost every
    /// caller ignores that — the error banner is the answer they want — but
    /// a notification action has no banner to show and has to know, and
    /// reading `actionError` to find out would mean clearing a message the
    /// user may be looking at.
    @discardableResult
    private func perform(
        quietly: Bool = false, from route: TranscriptRoute? = nil,
        _ body: (CompanionClient) async throws -> Void
    ) async -> Bool {
        guard let client, route.map(isCurrentTranscriptRoute) ?? true else { return false }
        do {
            try await body(client)
            return true
        } catch let error as APIError where error.isUnauthorized {
            guard route.map(isCurrentTranscriptRoute) ?? true else { return false }
            status = .unauthorized
            return false
        } catch {
            guard route.map(isCurrentTranscriptRoute) ?? true else { return false }
            if !quietly { recordActionError(error) }
            return false
        }
    }
}

/// A chat is a bot or a room. They share a thread, which is what every
/// message, approval and page is keyed by.
enum Chat: Identifiable, Hashable {
    case bot(Bot)
    case room(Room)

    var id: String {
        switch self {
        case let .bot(bot): return bot.id
        case let .room(room): return room.id
        }
    }

    static func == (left: Chat, right: Chat) -> Bool {
        switch (left, right) {
        case let (.bot(a), .bot(b)): return a.id == b.id
        case let (.room(a), .room(b)): return a.id == b.id
        default: return false
        }
    }

    func hash(into hasher: inout Hasher) {
        switch self {
        case let .bot(bot):
            hasher.combine(0)
            hasher.combine(bot.id)
        case let .room(room):
            hasher.combine(1)
            hasher.combine(room.id)
        }
    }

    var threadId: String {
        switch self {
        case let .bot(bot): return bot.threadId
        case let .room(room): return room.threadId
        }
    }

    var name: String {
        switch self {
        case let .bot(bot): return bot.name
        case let .room(room): return room.name
        }
    }

    var section: String? {
        switch self {
        case let .bot(bot): return bot.section
        case let .room(room): return room.section
        }
    }

    var isBot: Bool {
        if case .bot = self { return true }
        return false
    }

    /// Bot-to-bot DMs, not a user room.  Matches Mac Bot Chats.
    var isBotToBot: Bool {
        if case let .room(room) = self { return room.isBotToBot }
        return false
    }

    var subtitle: String {
        switch self {
        case let .bot(bot): return bot.title
        case let .room(room): return "\(room.memberIds.count) bots"
        }
    }

    var unread: Bool {
        switch self {
        case let .bot(bot): return bot.unread
        case let .room(room): return room.unread
        }
    }

    var busy: Bool {
        switch self {
        case let .bot(bot): return bot.busy ?? false
        case let .room(room): return room.isWorking
        }
    }

    /// A bot switched Off.  Rooms are never Off themselves: an Off member is
    /// skipped inside the room with a notice, and the room composer stays.
    var isOff: Bool {
        switch self {
        case let .bot(bot): return bot.isOff
        case .room: return false
        }
    }

    var color: String {
        switch self {
        case let .bot(bot): return bot.color
        case .room: return "blue"
        }
    }
}

/// A chat plus the two things a roster row shows that the record itself does
/// not carry: the preview line, and when any of its tasks last moved.
struct ChatSummary: Identifiable, Hashable {
    let chat: Chat
    let preview: String
    let lastActivity: Double
    let pinned: Bool

    var id: String { chat.id }
}

extension CompanionState {
    /// Everything worth showing in the chat list: pinned first, then most
    /// recently active. Unread is a badge, not a sort key — same as
    /// Messages.app and the Mac sidebar. Hidden bots stay hidden.
    ///
    /// The derived fields are computed once here rather than asked for as the
    /// list is sorted and filtered. Each one walks a thread's messages to
    /// reach the last of them, and a comparator is called O(n log n) times
    /// while the search predicate runs over every chat on every keystroke —
    /// so the same transcript was being traversed dozens of times per frame
    /// to produce an answer that had not changed. One pass, then sort the
    /// results.
    var chatSummaries: [ChatSummary] {
        let bots = self.bots.filter { $0.hidden != true }.map(Chat.bot)
        let rooms = self.rooms.map(Chat.room)
        let summaries = (bots + rooms)
            .map { chat in
                let last = newestLoadedMessage(for: chat)
                return ChatSummary(
                    chat: chat,
                    preview: Self.preview(of: last),
                    lastActivity: latestActivity(for: chat, newest: last),
                    pinned: Self.pinned(chat)
                )
            }
        // Pinned first, then newest activity, then the order the harness sent:
        // the same order the desktop sidebar draws (`ChatListOrder`).
        return ChatListOrder.stableOrder(summaries) { summary in
            (pinned: summary.pinned, activity: summary.lastActivity)
        }
    }

    private static func pinned(_ chat: Chat) -> Bool {
        if case let .bot(bot) = chat { return bot.pinned ?? false }
        return false
    }

    /// Newest loaded message across this chat's threads. Other tasks may
    /// not be hydrated yet; `latestActivity` still reads their stamps.
    ///
    /// Runs for every chat on every chat-list render, so it resolves the
    /// active leaf from the bot already in hand instead of letting
    /// `visibleTranscript(forThread:)` scan the whole roster per thread
    /// (BOTFLEET-3R). Rooms have no branching leaf.
    func newestLoadedMessage(for chat: Chat) -> Message? {
        var candidates = [Message]()
        switch chat {
        case let .bot(bot):
            let leaf = bot.activeLeafId
            if let last = visibleTranscript(forThread: bot.threadId, activeLeafId: leaf).last {
                candidates.append(last)
            }
            for task in bot.tasks ?? [] {
                if let last = visibleTranscript(forThread: task.threadId, activeLeafId: leaf).last ?? task.lastMessage {
                    candidates.append(last)
                }
            }
        case let .room(room):
            if let last = visibleTranscript(forThread: room.threadId, activeLeafId: nil).last {
                candidates.append(last)
            }
        }
        return candidates.max { $0.at < $1.at }
    }

    /// Roster timestamp: max of loaded transcripts and each task's
    /// `lastActivity`, so an unread update on a background task does not
    /// keep showing yesterday from the currently selected thread.
    func latestActivity(for chat: Chat) -> Double {
        latestActivity(for: chat, newest: newestLoadedMessage(for: chat))
    }

    /// `latestActivity(for:)` with the newest loaded message already found,
    /// so `chatSummaries` walks each chat's transcripts once, not twice.
    func latestActivity(for chat: Chat, newest: Message?) -> Double {
        let fromMessages = newest?.at
        switch chat {
        case let .bot(bot):
            let taskActivities = (bot.tasks ?? []).map { $0.lastActivity ?? $0.createdAt }
            return ChatListOrder.activity(
                createdAt: bot.createdAt,
                taskActivities: taskActivities,
                loadedMessageAt: fromMessages
            )
        case let .room(room):
            let taskActivities = (room.tasks ?? []).map { $0.lastActivity ?? $0.createdAt }
            return ChatListOrder.activity(
                createdAt: room.createdAt,
                taskActivities: taskActivities,
                loadedMessageAt: fromMessages
            )
        }
    }

    private func threadIds(for chat: Chat) -> [String] {
        switch chat {
        case let .bot(bot):
            let ids = (bot.tasks ?? []).map(\.threadId) + [bot.threadId]
            return Array(Set(ids))
        case let .room(room):
            return [room.threadId]
        }
    }

    /// The one line a roster row shows under the name, from whichever kind of
    /// message landed last.
    private static func preview(of last: Message?) -> String {
        guard let last else { return "" }
        switch last.kind {
        case .text: return last.text ?? ""
        // a pending card's question is the preview; the roster row already
        // says "waiting on you" beside it
        case .options:
            guard let card = last.card else { return "" }
            return card.isPending && !card.subtitle.isEmpty ? card.subtitle : card.title
        case .activity: return last.tool?.name ?? ""
        case .screen: return "Screenshot"
        case .unknown: return last.text ?? ""
        }
    }
}

/// One stretch of background execution time for a read.  Ends exactly once:
/// when the work finishes, or when iOS says the time is up.  The expiration
/// handler holds the object strongly so the task is always ended.
@MainActor
private final class VoiceBackgroundTime {
    private var id: UIBackgroundTaskIdentifier = .invalid

    init() {
        id = UIApplication.shared.beginBackgroundTask(withName: "Read Aloud") {
            MainActor.assumeIsolated { self.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// Turns AVAudioPlayer's completion callback into something a voice task can
/// await.  `finish` is idempotent, so a stop and a late callback cannot both
/// resume the waiter.
@MainActor
private final class ClipPlayback: NSObject, AVAudioPlayerDelegate {
    private var result: Bool?
    private var waiter: CheckedContinuation<Bool, Never>?
    var hasFinished: Bool { result != nil }

    func wait() async -> Bool {
        if let result { return result }
        return await withCheckedContinuation { waiter = $0 }
    }

    func finish(_ succeeded: Bool) {
        guard result == nil else { return }
        result = succeeded
        let waiter = waiter
        self.waiter = nil
        waiter?.resume(returning: succeeded)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.finish(flag) }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in self.finish(false) }
    }
}
