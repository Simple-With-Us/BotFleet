// Foreground reconciliation of Live Activities for exact bot conversations.
// Backgrounding ends ambient activities and keeps unanswered cards for the
// Lock Screen. The next fresh paired snapshot reconciles those cards.
import ActivityKit
import Combine
import Foundation
import CompanionCore

private extension Activity where Attributes == BotActivityAttributes {
    var approvalIdentity: LiveActivityApprovalCardIdentity? {
        let state = content.state
        guard state.kind == "needsYou", let requestID = state.requestId else { return nil }
        return .init(
            botID: attributes.botId, threadID: attributes.threadId, requestID: requestID,
            messageID: state.messageId, isPermission: state.isPermission
        )
    }
}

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
            pending == nil
                ? BotState.forBot(
                    bot,
                    last: state.visibleTranscript(forThread: threadID, activeLeafId: bot.activeLeafId).last
                )
                : .thinking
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
    private var preparingArtwork: Set<String> = []

    /// ActivityKit grants a short background window for a pushed activity's
    /// assets. An existing activity may already be present at cold launch.
    func observePushedActivities(session: Session) {
        observePushToStartToken(on: session)
        Task { [weak self, weak session] in
            let updates = Activity<BotActivityAttributes>.activityUpdates
            for activity in Activity<BotActivityAttributes>.activities {
                self?.prepareArtwork(activity, session: session)
            }
            for await activity in updates {
                guard let self, let session else { break }
                self.prepareArtwork(activity, session: session)
            }
        }
    }

    private func prepareArtwork(_ activity: Activity<BotActivityAttributes>, session: Session?) {
        let original = activity.content
        let state = original.state
        let attributes = activity.attributes
        guard let session, activity.activityState == .active,
              state.kind == "needsYou", state.avatar == nil,
              let stamp = attributes.approvalPairingId, let request = state.requestId,
              let choice = state.options.first(where: { !$0.isEmpty }),
              let target = LiveActivityApprovalTarget(
                  pairingID: stamp, botID: attributes.botId, threadID: attributes.threadId,
                  requestID: request, choice: choice, isPermission: state.isPermission, messageID: state.messageId
              ), !target.isLocal else { return }
        let inactiveMacKey = PushedActivityAvatarKey(
            pairingID: stamp, botID: target.botID, threadID: target.threadID, requestID: request,
            messageID: target.messageID, isPermission: state.isPermission, since: state.since
        )
        let allowsSelected = !lifecycle.updatesEnabled
        if !allowsSelected {
            scheduleSync(approvalPairingId: session.liveActivityApprovalStamp)
            guard (session.connection == nil || session.canPrepareInactiveMacArtwork),
                  inactiveMacKey?.isFresh(at: Date()) == true else { return }
        }
        guard preparingArtwork.count < 4, preparingArtwork.insert(activity.id).inserted else { return }
        Task {
            defer { preparingArtwork.remove(activity.id) }
            let apply: @MainActor @Sendable () async throws -> Bool = {
                try await session.withPushedActivityStill(for: target, inactiveMacKey: inactiveMacKey, allowsSelected: allowsSelected) { still, pairingID, placement in
                    // A foreground sync, a decision, or an APNs update may
                    // have overtaken the download. Never restore old choices.
                    guard !Task.isCancelled,
                          activity.activityState == .active, activity.content.state == state,
                          activity.content.staleDate == original.staleDate,
                          original.staleDate.map({ $0 > Date() }) != false,
                          activity.approvalIdentity?.matches(target.cardIdentity) == true
                    else { return false }
                    let avatar: BotActivityAvatar?
                    var staleDate = original.staleDate
                    switch placement {
                    case .selected:
                        guard !self.lifecycle.updatesEnabled else { return false }
                        avatar = self.avatarLoader.store(still, for: target, pairingID: pairingID)
                    case .inactiveMac:
                        guard let inactiveMacKey else { return false }
                        let expiry = state.since.addingTimeInterval(PushedActivityAvatarKey.lifetime)
                        staleDate = min(staleDate ?? expiry, expiry)
                        avatar = self.avatarLoader.storeInactiveMac(still, for: inactiveMacKey, pairingID: pairingID)
                    }
                    guard let avatar else { return false }
                    var refreshed = state
                    refreshed.avatar = avatar
                    if placement == .selected { refreshed.avatarColor = still.color }
                    await activity.update(ActivityContent(state: refreshed, staleDate: staleDate,
                                                          relevanceScore: original.relevanceScore))
                    return true
                }
            }
            _ = await BackgroundRefreshCoordinator.run(timeoutNanoseconds: 12_000_000_000) { try await apply() }
        }
    }

    func attach(to session: Session) {
        self.session = session
        cancellable = session.$state.combineLatest(session.$liveActivityPairing)
            .debounce(for: .milliseconds(400), scheduler: DispatchQueue.main)
            .sink { [weak self, weak session] _ in
                guard let session else { return }
                self?.avatarLoader.discardInvalid(in: session)
                self?.scheduleSync(approvalPairingId: session.liveActivityApprovalStamp)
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
    /// activity is running. Subscribe once at launch, including a launch
    /// with no scene, and seed the session with the current system value.
    private func observePushToStartToken(on session: Session) {
        Task { [weak session] in
            let updates = Activity<BotActivityAttributes>.pushToStartTokenUpdates
            if let current = Activity<BotActivityAttributes>.pushToStartToken {
                await session?.synchronizePushToStartToken(current.map { String(format: "%02x", $0) }.joined())
            }
            for await tokenData in updates {
                guard let session else { return }
                let hex = tokenData.map { String(format: "%02x", $0) }.joined()
                await session.synchronizePushToStartToken(hex)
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
        let verifiedPairing = session.verifiedLiveActivityPairing
        func isVerifiedRemote(_ activity: Activity<BotActivityAttributes>) -> Bool {
            guard let verifiedPairing, session.verifiedLiveActivityPairing == verifiedPairing else { return false }
            return verifiedPairing.alias.matchesRemote(activity.attributes.approvalPairingId, activeLocalStamp: approvalPairingId)
        }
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
            let line: String
            if let pending, pending.card.isPermission, pending.messageID == "native-approval-\(pending.requestID)" {
                line = NativeApprovalActivity.permissionPreview(pending.card.subtitle)
            } else {
                line = update.line.isEmpty ? (pending?.card.title ?? "") : update.line
            }
            let content = BotActivityAttributes.ContentState(
                face: face.rawValue,
                kind: kind,
                headline: liveActivityHeadline(bot.name, kind: update.kind),
                line: line,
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
            let activities = Activity<BotActivityAttributes>.activities
            let local = activities.filter { key.matches($0.attributes) }
            let remote: [Activity<BotActivityAttributes>]
            if let pending {
                let expected = LiveActivityApprovalCardIdentity(
                    botID: key.botID, threadID: key.threadID, requestID: pending.requestID,
                    messageID: pending.messageID, isPermission: pending.card.isPermission
                )
                remote = activities.filter {
                    isVerifiedRemote($0) && $0.approvalIdentity?.matches(expected, allowingMissingMessageID: true) == true
                }
            } else {
                remote = []
            }
            // Keep the pushed card when it represents this exact approval. Its
            // authenticated stamp stays intact while the phone prepares its art.
            let existing = remote.first ?? local.first { activity in
                let current = activity.content.state
                return current.requestId.map { Data($0.utf8) } == content.requestId.map { Data($0.utf8) }
                    && current.messageId.map { Data($0.utf8) } == content.messageId.map { Data($0.utf8) }
            }

            // After a replacement, an ActivityKit button from the old card
            // cannot acquire the new request by reusing the same activity ID.
            for stale in local + remote where stale.id != existing?.id {
                guard permitsContent(key: key, bot: bot, pending: pending, generation: generation) else { break }
                guard key.matches(stale.attributes) || isVerifiedRemote(stale) else { continue }
                await stale.end(nil, dismissalPolicy: .immediate)
            }
            guard permitsContent(key: key, bot: bot, pending: pending, generation: generation) else { continue }
            if existing?.content.state == content { continue }

            let previous = lastSent[key]
            let newAsk = remote.isEmpty && pending != nil && previous != nil && (
                previous?.requestId.map { Data($0.utf8) } != content.requestId.map { Data($0.utf8) }
                    || previous?.messageId.map { Data($0.utf8) } != content.messageId.map { Data($0.utf8) }
            )
            let alert = newAsk ? AlertConfiguration(
                title: LocalizedStringResource(stringLiteral: content.headline),
                body: LocalizedStringResource(stringLiteral: content.line),
                sound: .default
            ) : nil
            if let existing {
                guard key.matches(existing.attributes) || isVerifiedRemote(existing) else { continue }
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
            if isVerifiedRemote(activity) {
                if Self.isSettled(activity, in: session.state) {
                    await activity.end(nil, dismissalPolicy: .immediate)
                }
                continue
            }
            guard attributes.approvalPairingId?.utf8.elementsEqual(approvalPairingId.utf8) == true else { continue }
            let key = ActivityKey(botID: attributes.botId, threadID: attributes.threadId, pairingID: approvalPairingId)
            guard !currentKeys.contains(key) else { continue }
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    private static func isSettled(_ activity: Activity<BotActivityAttributes>, in state: CompanionState) -> Bool {
        let attributes = activity.attributes
        guard let expected = activity.approvalIdentity, let requestID = activity.content.state.requestId else { return false }
        let rows = state.transcript(forThread: attributes.threadId).filter {
            $0.card?.requestId?.utf8.elementsEqual(requestID.utf8) == true
        }
        guard rows.count == 1, let row = rows.first, row.role == .bot, row.kind == .options,
              let card = row.card, !card.isPending else { return false }
        func exactThread(_ id: String) -> Bool { id.utf8.elementsEqual(attributes.threadId.utf8) }
        let bots = state.bots.filter { exactThread($0.threadId) || $0.tasks?.contains(where: { exactThread($0.threadId) }) == true }
        let rooms = state.rooms.filter { exactThread($0.threadId) || $0.tasks?.contains(where: { exactThread($0.threadId) }) == true }
        guard bots.count + rooms.count == 1 else { return false }
        let senderMatches = row.from?.botId.utf8.elementsEqual(attributes.botId.utf8)
        if let bot = bots.first {
            guard bot.id.utf8.elementsEqual(attributes.botId.utf8), senderMatches != false else { return false }
        } else if let room = rooms.first {
            guard room.memberIds.contains(where: { $0.utf8.elementsEqual(attributes.botId.utf8) }),
                  senderMatches == true else { return false }
        }
        return expected.matches(.init(
            botID: attributes.botId, threadID: attributes.threadId, requestID: requestID,
            messageID: row.id, isPermission: card.isPermission
        ), allowingMissingMessageID: true)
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
            guard !matchingActivities(target).isEmpty else { throw DeliveryFailed() }
            let pairing = session.verifiedLiveActivityPairing
            let localStamp = session.liveActivityApprovalStamp
            let originalIDs = Set(matchingActivities(target, alias: pairing?.alias, localStamp: localStamp).map(\.id))
            guard await session.answerFromLiveActivity(target) else { throw DeliveryFailed() }
            for id in originalIDs {
                let alias = session.verifiedLiveActivityPairing == pairing ? pairing?.alias : nil
                if let activity = matchingActivities(target, alias: alias, localStamp: localStamp).first(where: { $0.id == id }) {
                    await activity.end(nil, dismissalPolicy: .immediate)
                }
            }
        }
    }

    private static func matchingActivities(
        _ target: LiveActivityApprovalTarget, alias: LiveActivityPairingAlias? = nil, localStamp: String? = nil
    ) -> [Activity<BotActivityAttributes>] {
        Activity<BotActivityAttributes>.activities.filter { activity in
            guard let stamp = activity.attributes.approvalPairingId, let identity = activity.approvalIdentity,
                  activity.content.state.options.contains(where: { $0.utf8.elementsEqual(target.choice.utf8) })
            else { return false }
            if stamp.utf8.elementsEqual(target.pairingID.utf8) {
                // The exact pushed activity can gain a row ID while its tap
                // is in flight. Initial tap validation still requires equality.
                let upgradedRemote = target.messageID == nil && localStamp.map {
                    alias?.matchesRemote(stamp, activeLocalStamp: $0) == true
                } == true
                return identity.matches(target.cardIdentity, allowingMissingMessageID: upgradedRemote)
            }
            guard let alias, let localStamp, alias.connects(stamp, target.pairingID, activeLocalStamp: localStamp)
            else { return false }
            return identity.matches(target.cardIdentity, allowingMissingMessageID: true)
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
