// Foreground reconciliation of Live Activities for exact bot conversations.
// Backgrounding ends ambient activities and keeps unanswered cards for the
// Lock Screen. The next fresh paired snapshot reconciles those cards.
import ActivityKit
import Combine
import Foundation
import CompanionCore

@MainActor
final class LiveActivityCoordinator {
    struct ActivityKey: Hashable, Sendable {
        let botID: String
        let threadID: String
        let pairingID: String

        private var bytes: [Data] { [botID, threadID, pairingID].map { Data($0.utf8) } }
        static func == (left: Self, right: Self) -> Bool { left.bytes == right.bytes }
        func hash(into hasher: inout Hasher) { hasher.combine(bytes) }

        func matches(_ attributes: BotActivityAttributes) -> Bool {
            attributes.botId.utf8.elementsEqual(botID.utf8)
                && attributes.threadId.utf8.elementsEqual(threadID.utf8)
                && attributes.approvalPairingId?.utf8.elementsEqual(pairingID.utf8) == true
        }

        func face(for bot: Bot, pending: ChatUpdate.PendingApproval?, in state: CompanionState) -> BotState {
            pending == nil ? BotState.forBot(bot, last: state.visibleTranscript(forThread: threadID).last) : .thinking
        }
    }

    private var cancellable: AnyCancellable?
    private var lastSent: [ActivityKey: BotActivityAttributes.ContentState] = [:]
    /// When each activity's current kind began, so updates do not reset the clock.
    private var since: [ActivityKey: (kind: String, at: Date)] = [:]
    private var lifecycle = LiveActivityLifecycle()
    /// ActivityKit mutations run in order.  Background teardown therefore
    /// finishes before a rapid foreground return can recreate an activity.
    private var activityWork: Task<Void, Never>?
    private var resumeRefresh: Task<Void, Never>?
    private var connectionCancellable: AnyCancellable?
    private var avatarPairingCancellable: AnyCancellable?
    private var avatarAuthorizationCancellable: AnyCancellable?
    private let avatarLoader = LiveActivityAvatarLoader()
    private weak var session: Session?

    func attach(to session: Session) {
        self.session = session
        observePushToStartToken(on: session)
        cancellable = session.$state
            .map { [weak session] _ in session?.liveActivityApprovalStamp }
            .debounce(for: .milliseconds(400), scheduler: DispatchQueue.main)
            .sink { [weak self, weak session] pairingID in
                if let session { self?.avatarLoader.discardInvalid(in: session) }
                self?.scheduleSync(approvalPairingId: pairingID)
            }
        connectionCancellable = session.$connection
            .map { $0?.id }
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] connectionId in
                self?.handlePairingChange(isPaired: connectionId != nil)
            }
        avatarPairingCancellable = session.$liveActivityPairingID
            .removeDuplicates { previous, next in
                previous.map { Data($0.utf8) } == next.map { Data($0.utf8) }
            }
            .sink { [weak self] pairingID in self?.avatarLoader.bind(to: pairingID) }
        avatarAuthorizationCancellable = session.$status
            .filter { $0 == .unauthorized }
            .sink { [weak self] _ in self?.avatarLoader.invalidate() }
    }

    func transition(to phase: LiveActivityLifecyclePhase) {
        handle(lifecycle.transition(to: phase))
    }

    private func handlePairingChange(isPaired: Bool) {
        avatarLoader.invalidate()
        handle(lifecycle.pairingChanged(isPaired: isPaired))
    }

    private func handle(_ action: LiveActivityLifecycleAction?) {
        switch action {
        case .awaitFreshState:
            awaitFreshState()
        case .endAll:
            endAll()
        case .endAmbient:
            endAmbientActivities()
        case .resetAndAwaitFreshState:
            endAll()
            awaitFreshState()
        case nil:
            break
        }
    }

    private func awaitFreshState() {
        let generation = lifecycle.generation
        resumeRefresh?.cancel()
        guard let session else { return }
        resumeRefresh = Task { [weak self, weak session] in
            guard await session?.refreshLiveActivityState() != nil else { return }
            guard !Task.isCancelled, let self,
                  self.lifecycle.acceptFreshState(for: generation)
            else { return }
            self.scheduleSync(approvalPairingId: session?.liveActivityApprovalStamp)
        }
    }

    /// Watch the per-device push-to-start token and hand it to the sidecar.
    ///
    /// This is the credential that makes an ask reachable when the app is *not*
    /// running: the sidecar uses it to start an ActivityKit activity from an
    /// APNs push, which is the only way a Lock Screen card appears for a phone
    /// whose app has been killed.  ActivityKit mints it whether or not an
    /// activity is running, so this is observed once at attach rather than per
    /// activity.
    ///
    /// The sequence re-emits on rotation, so every value is posted and the last
    /// one wins on the sidecar.
    private func observePushToStartToken(on session: Session) {
        Task { [weak session] in
            for await tokenData in Activity<BotActivityAttributes>.pushToStartTokenUpdates {
                guard let session else { return }
                let hex = tokenData.map { String(format: "%02x", $0) }.joined()
                await session.registerLiveActivityToken(hex, kind: .pushToStart)
            }
        }
    }

    private func endAll() {
        resumeRefresh?.cancel()
        resumeRefresh = nil
        lastSent.removeAll()
        since.removeAll()
        enqueueActivityWork {
            for activity in Activity<BotActivityAttributes>.activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    /// Backgrounding ends decoration, not a decision.  An activity still
    /// waiting on an answer stays on the Lock Screen, because that is the one
    /// card worth reading with the phone in a pocket; a working bot or an
    /// unread thread goes, since a local-only stream cannot keep either honest.
    /// The retained card is reconciled by the first foreground `sync`.
    private func endAmbientActivities() {
        resumeRefresh?.cancel()
        resumeRefresh = nil
        enqueueActivityWork {
            for activity in Activity<BotActivityAttributes>.activities {
                let state = activity.content.state
                guard !LiveActivityRetention.shouldRetain(
                    kind: state.kind, requestId: state.requestId, options: state.options
                ) else { continue }
                if let pairingID = activity.attributes.approvalPairingId {
                    let key = ActivityKey(botID: activity.attributes.botId, threadID: activity.attributes.threadId, pairingID: pairingID)
                    self.lastSent.removeValue(forKey: key)
                    self.since.removeValue(forKey: key)
                }
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    private func permitsActivityWork(generation: Int, approvalPairingId: String) -> Bool {
        lifecycle.permitsUpdates(from: generation)
            && session?.liveActivityApprovalStamp?.utf8.elementsEqual(approvalPairingId.utf8) == true
    }

    private func scheduleSync(approvalPairingId: String?) {
        let generation = lifecycle.generation
        guard let approvalPairingId, permitsActivityWork(generation: generation, approvalPairingId: approvalPairingId) else { return }
        enqueueActivityWork { [weak self] in
            await self?.sync(generation: generation, approvalPairingId: approvalPairingId)
        }
    }

    private func enqueueActivityWork(_ work: @escaping @MainActor () async -> Void) {
        let previous = activityWork
        activityWork = Task {
            await previous?.value
            await work()
        }
    }

    private func sync(generation: Int, approvalPairingId: String) async {
        guard permitsActivityWork(generation: generation, approvalPairingId: approvalPairingId),
              let session, session.status != .unauthorized,
              ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let state = session.state
        let updates = state.liveActivityUpdates
        var wantedKeys = Set<ActivityKey>()
        avatarLoader.retain(Set(updates.map {
            ActivityKey(botID: $0.chat.id, threadID: $0.threadID, pairingID: approvalPairingId)
        }))

        for update in updates {
            guard permitsActivityWork(generation: generation, approvalPairingId: approvalPairingId) else { return }
            guard case .bot(let bot) = update.chat else { continue }
            let key = ActivityKey(botID: bot.id, threadID: update.threadID, pairingID: approvalPairingId)
            let pending = update.pendingApproval
            guard permitsContent(key: key, bot: bot, pending: pending, generation: generation),
                  wantedKeys.insert(key).inserted else { continue }

            let face = key.face(for: bot, pending: pending, in: state)
            let avatar = avatarLoader.reference(for: key, pending: pending, in: session) { [weak self] in
                self?.scheduleSync(approvalPairingId: key.pairingID)
            }
            let kind = liveActivityKind(update.kind)
            if since[key]?.kind != kind { since[key] = (kind, Date()) }
            let content = BotActivityAttributes.ContentState(
                face: face.rawValue,
                kind: kind,
                headline: liveActivityHeadline(bot.name, kind: update.kind),
                line: update.line.isEmpty ? (pending?.card.title ?? "") : update.line,
                requestId: pending?.requestID,
                // Preserve exact wire choices. The widget removes standing
                // grants before drawing any buttons.
                options: pending?.card.options ?? [],
                isPermission: pending?.card.isPermission ?? false,
                since: since[key]?.at ?? Date(),
                avatar: avatar,
                avatarColor: String(bot.color.prefix(32)),
                messageId: pending?.messageID
            )
            let matches = Activity<BotActivityAttributes>.activities.filter { key.matches($0.attributes) }
            let existing = matches.first { activity in
                let current = activity.content.state
                return current.requestId.map { Data($0.utf8) } == content.requestId.map { Data($0.utf8) }
                    && current.messageId.map { Data($0.utf8) } == content.messageId.map { Data($0.utf8) }
            }

            // After a replacement, an ActivityKit button from the old card
            // cannot acquire the new request by reusing the same activity ID.
            for stale in matches where stale.id != existing?.id {
                guard permitsContent(key: key, bot: bot, pending: pending, generation: generation) else { break }
                await stale.end(nil, dismissalPolicy: .immediate)
            }
            guard permitsContent(key: key, bot: bot, pending: pending, generation: generation) else { continue }
            if existing?.content.state == content { continue }

            let previous = lastSent[key]
            let newAsk = pending != nil && previous != nil && (
                previous?.requestId.map { Data($0.utf8) } != content.requestId.map { Data($0.utf8) }
                    || previous?.messageId.map { Data($0.utf8) } != content.messageId.map { Data($0.utf8) }
            )
            let alert = newAsk ? AlertConfiguration(
                title: LocalizedStringResource(stringLiteral: content.headline),
                body: LocalizedStringResource(stringLiteral: content.line),
                sound: .default
            ) : nil
            if let existing {
                await existing.update(.init(state: content, staleDate: nil), alertConfiguration: alert)
            } else {
                await requestActivity(bot: bot, key: key, pending: pending, content: content, alert: alert, generation: generation)
            }
            if permitsContent(key: key, bot: bot, pending: pending, generation: generation) {
                lastSent[key] = content
            }
        }

        guard permitsActivityWork(generation: generation, approvalPairingId: approvalPairingId) else { return }
        let currentKeys = Set(session.state.liveActivityUpdates.map {
            ActivityKey(botID: $0.chat.id, threadID: $0.threadID, pairingID: approvalPairingId)
        })
        avatarLoader.retain(currentKeys)
        lastSent = lastSent.filter { currentKeys.contains($0.key) }
        since = since.filter { currentKeys.contains($0.key) }
        for activity in Activity<BotActivityAttributes>.activities {
            #if DEBUG
            if Self.isPreviewFixture(activity) { continue }
            #endif
            guard permitsActivityWork(generation: generation, approvalPairingId: approvalPairingId) else { return }
            let attributes = activity.attributes
            guard attributes.approvalPairingId?.utf8.elementsEqual(approvalPairingId.utf8) == true else { continue }
            let key = ActivityKey(botID: attributes.botId, threadID: attributes.threadId, pairingID: approvalPairingId)
            guard !currentKeys.contains(key) else { continue }
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private func permitsContent(key: ActivityKey, bot: Bot, pending: ChatUpdate.PendingApproval?, generation: Int) -> Bool {
        guard permitsActivityWork(generation: generation, approvalPairingId: key.pairingID),
              let session, session.status != .unauthorized,
              let current = session.state.bots.first(where: { $0.id.utf8.elementsEqual(key.botID.utf8) }),
              current.avatarUrl.map({ Data($0.utf8) }) == bot.avatarUrl.map({ Data($0.utf8) }),
              current.avatarCrop == bot.avatarCrop,
              current.color.utf8.elementsEqual(bot.color.utf8) else { return false }
        guard let pending else { return current.threadId.utf8.elementsEqual(key.threadID.utf8) }
        return pending.threadID.utf8.elementsEqual(key.threadID.utf8)
            && session.state.pendingApproval(matching: pending, in: .bot(current)) != nil
    }

    // IMPORTANT: Activity.request() performs a synchronous XPC call to
    // SpringBoard under the hood.  Calling it while on @MainActor blocks the
    // main thread for 2+ seconds and trips the app-hang watchdog (BOTFLEET-E).
    // Hand off to a nonisolated context, await the result, then hop back to
    // check the lifecycle guard and fire the alerting update.
    private nonisolated func requestActivity(
        bot: Bot,
        key: ActivityKey,
        pending: ChatUpdate.PendingApproval?,
        content: BotActivityAttributes.ContentState,
        alert: AlertConfiguration?,
        generation: Int
    ) async {
        // Check the lifecycle gate before touching ActivityKit (main-actor).
        guard await permitsContent(key: key, bot: bot, pending: pending, generation: generation) else { return }

        let attributes = BotActivityAttributes(
            botId: key.botID, threadId: key.threadID, approvalPairingId: key.pairingID, name: bot.name, color: bot.color
        )

        // Activity.request() does a synchronous XPC round-trip; run it on a
        // background executor so it never touches the main thread directly.
        let activity: Activity<BotActivityAttributes>? = await Task.detached(priority: .userInitiated) {
            // `.token` so the sidecar can later update or end this activity
            // remotely; the per-activity token it mints is deliberately NOT
            // posted, because the sidecar keeps one slot per device and that
            // slot belongs to the push-to-start token.
            try? Activity.request(
                attributes: attributes,
                content: .init(state: content, staleDate: nil),
                pushType: .token
            )
        }.value

        guard let activity else { return }

        // Back on a background thread — do the lifecycle check and any
        // alerting update (both are async, not main-actor bound).
        guard await permitsContent(key: key, bot: bot, pending: pending, generation: generation) else {
            await activity.end(nil, dismissalPolicy: .immediate)
            return
        }
        // A fresh activity cannot alert on request; one immediate alerting
        // update does it.  Only trigger for a genuinely new ask.
        if let alert {
            await activity.update(.init(state: content, staleDate: nil), alertConfiguration: alert)
        }
    }
}

func liveActivityKind(_ kind: ChatUpdate.Kind) -> String {
    switch kind {
    case .needsYou: return "needsYou"
    case .working: return "working"
    case .toReview: return "toReview"
    }
}

func liveActivityHeadline(_ name: String, kind: ChatUpdate.Kind) -> String {
    switch kind {
    case .needsYou: return "\(name) needs you"
    case .working: return "\(name) is working"
    case .toReview: return "\(name) has an update"
    }
}

/// Answering from the island or the Lock Screen, in a process that may have
/// no UI at all.
///
/// A `LiveActivityIntent` runs in the **app's** process: the system launches
/// it in the background and performs the intent there.  The SwiftUI scene never
/// comes on screen for that launch, so anything wired from `onAppear` — which
/// is where this used to be installed — is `nil` at exactly the moment the
/// Lock Screen button is tapped, and the tap silently did nothing.
///
/// So the route is installed from `CompanionApp.init`, the first code this
/// process runs, and the session is rebuilt on demand inside the intent
/// rather than assumed.  The card is dismissed here too: with the app
/// backgrounded there is no `sync` to redraw it, so the buttons would sit on
/// the Lock Screen claiming an approval that already landed.
@MainActor
enum LiveActivityApprovalRoute {
    static func install(session: Session) {
        AnswerApprovalIntent.handler = { [weak session] botId, threadId, requestId, choice, isPermission, pairingId, messageId in
            guard let session, let target = LiveActivityApprovalTarget(
                pairingID: pairingId, botID: botId, threadID: threadId,
                requestID: requestId, choice: choice, isPermission: isPermission, messageID: messageId
            ) else { throw DeliveryFailed() }
            let originalIDs = Set(matchingActivities(target).map(\.id))
            guard !originalIDs.isEmpty else { throw DeliveryFailed() }
            guard await session.answerFromLiveActivity(target) else { throw DeliveryFailed() }
            for id in originalIDs {
                if let activity = matchingActivities(target).first(where: { $0.id == id }) {
                    await activity.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
    }

    private static func matchingActivities(_ target: LiveActivityApprovalTarget) -> [Activity<BotActivityAttributes>] {
        Activity<BotActivityAttributes>.activities.filter { activity in
            let state = activity.content.state
            return activity.attributes.botId.utf8.elementsEqual(target.botID.utf8)
                && activity.attributes.threadId.utf8.elementsEqual(target.threadID.utf8)
                && activity.attributes.approvalPairingId?.utf8.elementsEqual(target.pairingID.utf8) == true
                && state.requestId?.utf8.elementsEqual(target.requestID.utf8) == true
                && state.messageId.map { Data($0.utf8) } == target.messageID.map { Data($0.utf8) }
                && state.kind == "needsYou"
                && state.isPermission == target.isPermission
                && state.options.contains { $0.utf8.elementsEqual(target.choice.utf8) }
        }
    }

    private struct DeliveryFailed: LocalizedError {
        var errorDescription: String? { "BotFleet couldn’t deliver that answer." }
    }
}

#if DEBUG
extension LiveActivityCoordinator {
    /// A real ActivityKit request with fixture content, so the Lock Screen card
    /// and its buttons can be seen on a simulator that has no paired harness.
    /// DEBUG only, and only from the `-live-activity-preview` launch argument.
    static let previewBotId = "preview-bot"

    static func isPreviewFixture(_ activity: Activity<BotActivityAttributes>) -> Bool {
        activity.attributes.botId == previewBotId
    }

    static func startPreviewActivity() {
        let content = BotActivityAttributes.ContentState(
            face: BotState.thinking.rawValue,
            kind: "needsYou",
            headline: "Forge needs you",
            line: "Run `rm -rf build/cache` in the BotFleet repo?",
            requestId: "preview-request",
            options: ["Allow", "Deny"],
            isPermission: true,
            since: Date(),
            messageId: "preview-message"
        )
        Task.detached(priority: .userInitiated) {
            try? Activity.request(
                attributes: BotActivityAttributes(
                    botId: previewBotId,
                    threadId: "preview-thread",
                    approvalPairingId: "fixture-preview-pairing",
                    name: "Forge",
                    color: "coral"
                ),
                content: .init(state: content, staleDate: nil),
                pushType: nil
            )
        }
    }
}
#endif
