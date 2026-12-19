// The client's state, and the fold that maintains it.
//
// This mirrors the reducer in `src/state/store.tsx`, and is deliberately a
// plain struct with a pure `apply(_:)` rather than anything observable: the
// fold is the part worth testing, and it should be testable without a
// server, a socket, or a UI.
//
// The harness has already turned provider events into settled messages, so
// the work here is small — append, patch, replace. That is the whole reason
// a phone client is a weekend of work rather than a rewrite.
import Foundation

/// Captures the reducer position before an asynchronous snapshot request.
/// A later hydrate may replace state only if no frame landed meanwhile.
public struct HydrationToken: Equatable, Sendable {
    fileprivate let stateID: UUID
    fileprivate let revision: UInt64
}

public struct CompanionState: Sendable {
    public var bots: [Bot] = []
    public var rooms: [Room] = []
    // Native live messages have no branch ancestry even if imported history does.
    private var supportsConversationBranches = true
    /// Transcripts by thread, which is the key both bots and rooms share.
    public var messages: [String: [Message]] = [:]
    /// Whether there is more transcript above what we hold, per thread.
    public var hasMore: [String: Bool] = [:]
    /// The last frame we folded — what a reconnect resumes from.
    public var cursor: String?
    /// Notifications that arrived while connected, newest last. Kept as a
    /// small recent window until the app has a real notification surface.
    public var notifications: [NotificationFrame] = []
    /// The reply being typed, per thread — cleared when it settles into a
    /// `Message`. Not persisted and not hydrated: it is what is happening
    /// right now, and a reconnect that missed it gets the settled message
    /// instead, which is strictly better.
    public var streaming: [String: String] = [:]
    /// The bot's reasoning, per thread, when the provider emits it. Kept
    /// apart from `streaming` because it is not the answer — running them
    /// together reads as the bot contradicting itself mid-sentence.
    public var reasoning: [String: String] = [:]
    /// A phone can render the latest steps without splitting the entire turn.
    public internal(set) var reasoningWindows: [String: ReasoningWindow] = [:]
    /// The latest frame of each bot's computer, base64, while something is
    /// watching. Only ever populated when the stream was opened with
    /// `screens=on`, and only the newest frame is kept — these are hundreds
    /// of kilobytes each and a history of them is worth nothing.
    public var screens: [String: ScreenFrame] = [:]
    /// Mid-turn sends waiting in the server steer-queue, keyed by thread.
    /// The harness holds those lines out of `messages[]` until drain, so
    /// the phone has to remember the 202 `queueId` or the user's words vanish.
    public var pendingQueued: [String: [QueuedSend]] = [:]
    /// queueIds whose drain frame beat the POST continuation. One-shot.
    public var consumedQueueIds: [String: Set<String>] = [:]
    /// The thread open for reading when it is not its bot's active
    /// (execution) thread, with the bot that owns it. Viewing is passive:
    /// it never moves `Bot.threadId`, so the running turn keeps its target.
    /// Fed by `GET /api/threads/:threadId/messages`, like scrollback, and
    /// kept live by the same message frames, applied by threadId.
    public var viewedBotId: String?
    public var viewedThreadId: String?
    /// Viewed threads whose first transcript page is still in flight.
    public var loadingThread: [String: Bool] = [:]
    /// Viewed threads whose first transcript page has been fetched. Frames
    /// that land on a retained thread before any open only buffer into
    /// `messages[]` — they never set this, so opening the thread later
    /// still fetches full history and merges those frames after the page.
    public var loadedThread: [String: Bool] = [:]
    /// The paired Mac's update status, from the last fetch or `update.status`
    /// event.  `nil` until the first of either arrives — not the same as "up
    /// to date", which is a real answer this has to wait for.
    public var macUpdateStatus: MacUpdateStatus?
    /// Background jobs by conversation (thread id), from `jobs` frames and
    /// `GET /api/jobs`.  A thread with none has no entry, so the header can ask
    /// "does this have a pill" with one lookup.
    public private(set) var jobsByThread: [String: [JobSnapshot]] = [:] {
        didSet {
            var index: [String: JobSnapshot] = [:]
            for jobs in jobsByThread.values {
                for job in jobs { index[job.id] = job }
            }
            jobIndex = index
        }
    }
    /// Every job by id, rebuilt whenever `jobsByThread` changes (see `job(id:)`).
    private var jobIndex: [String: JobSnapshot] = [:]
    /// Monotonic reducer position used to reject snapshots fetched before a
    /// newer stream frame was folded.
    private let hydrationStateID = UUID()
    private var hydrationRevision: UInt64 = 0
    // A message in another chat cannot supersede a Room setting.  Record
    // only roster replacements and changes to this Room's editable fields.
    private var rosterRevision: UInt64 = 0
    private var roomEditRevisions: [String: UInt64] = [:]

    public init() {}

    public var hydrationToken: HydrationToken {
        HydrationToken(stateID: hydrationStateID, revision: hydrationRevision)
    }

    /// A delayed acknowledgement must not overwrite ordered Room events,
    /// even if the latest event restored the value from before the request.
    @discardableResult
    public mutating func confirmRoomEdit(
        _ change: HostedRoomChange, original: Room, ifUnchangedSince token: HydrationToken
    ) -> Bool {
        guard hydrationStateID == token.stateID,
              let index = rooms.firstIndex(where: { $0.id.utf8.elementsEqual(original.id.utf8) }) else { return false }
        if change.isConfirmed(by: rooms[index], original: original) { return true }
        let lastEdit = roomEditRevisions[original.id] ?? rosterRevision
        guard lastEdit <= token.revision,
              change.isCurrent(in: rooms[index], original: original) else { return false }
        switch change {
        case .rename(let name): rooms[index].name = name
        case .responder(let choice): rooms[index].defaultResponder = choice
        }
        hydrationRevision &+= 1
        roomEditRevisions[original.id] = hydrationRevision
        return true
    }

    // MARK: - Reading

    /// Named `transcript`, not `messages`: sharing a base name with the
    /// stored property compiles but reads as if one shadows the other.
    public func transcript(forThread threadId: String) -> [Message] {
        messages[threadId] ?? []
    }

    /// An annotation receipt updates only the captured recording's review.
    @discardableResult
    public mutating func confirmRecordingEdit(
        _ edit: MacRecordingEdit, review: RecordingReview, ifUnchangedSince token: HydrationToken
    ) -> Bool {
        let target = edit.reference.target
        guard hydrationStateID == token.stateID,
              edit.accepts(review),
              let thread = messages.keys.first(where: { $0.utf8.elementsEqual(target.threadId.utf8) }),
              var rows = messages[thread]
        else { return false }
        let matches = rows.indices.filter { rows[$0].id.utf8.elementsEqual(edit.reference.messageID.utf8) }
        guard matches.count == 1, let index = matches.first, edit.matchesRecording(rows[index]) else { return false }
        if MacRecordingEdit.sameReview(rows[index].recordingReview, review) { return true }
        guard MacRecordingEdit.sameReview(rows[index].recordingReview, edit.expectedReview) else { return false }
        rows[index].recordingReview = review
        messages[thread] = rows
        hydrationRevision &+= 1
        return true
    }

    /// The earliest held message that can serve as a persisted page boundary.
    /// A broker approval is displayed in place without becoming a database cursor.
    public func persistedTranscriptCursor(forThread threadId: String) -> String? {
        transcript(forThread: threadId).first(where: { !$0.isNativeApprovalProjection })?.id
    }

    /// Capture pending projections before an asynchronous native refresh.
    public func pendingNativeApprovalIDs(forThread threadId: String) -> Set<Data> {
        guard !supportsConversationBranches else { return [] }
        return Set(transcript(forThread: threadId).lazy.filter {
            $0.isNativeApprovalProjection && $0.card?.isPending == true
        }.map { Data($0.id.utf8) })
    }

    /// A native latest page includes all current pending cards for this
    /// thread. Withdraw only projections held before the request began.
    public mutating func reconcileNativeApprovals(
        forThread threadId: String, observed: Set<Data>, latest: [Message]
    ) {
        guard !supportsConversationBranches, !observed.isEmpty, var existing = messages[threadId] else { return }
        let current = Set(latest.lazy.filter(\.isNativeApprovalProjection).map { Data($0.id.utf8) })
        let missing = observed.subtracting(current)
        let count = existing.count
        existing.removeAll {
            $0.isNativeApprovalProjection && $0.card?.isPending == true && missing.contains(Data($0.id.utf8))
        }
        guard existing.count != count else { return }
        messages[threadId] = existing
        hydrationRevision &+= 1
    }

    /// The active branch of a bot conversation. Rooms and legacy linear
    /// threads return their full transcript.
    public func visibleTranscript(forThread threadId: String) -> [Message] {
        let leaf = supportsConversationBranches ? bot(forThread: threadId)?.activeLeafId : nil
        return visibleTranscript(forThread: threadId, activeLeafId: leaf)
    }

    /// An exact branch for actions on persisted messages. A branch update can
    /// arrive before its messages, so a known leaf must be loaded first.
    /// Rooms and retained threads pass nil.
    public func confirmedVisibleTranscript(forThread threadId: String, activeLeafId: String?) -> [Message]? {
        if supportsConversationBranches, let activeLeafId {
            let candidates = transcript(forThread: threadId).filter { $0.id == activeLeafId }
            guard candidates.count == 1, let leaf = candidates.first,
                  leaf.id.utf8.elementsEqual(activeLeafId.utf8) else { return nil }
        }
        return visibleTranscript(forThread: threadId, activeLeafId: activeLeafId)
    }

    /// `visibleTranscript(forThread:)` with the owning bot's leaf already
    /// resolved, so callers that already hold the bot skip the roster scan.
    /// Pass `nil` for rooms. Whole-roster passes (the chat list) must use
    /// this: `bot(forThread:)` walks every bot and task, and calling it per
    /// thread hung the main thread for ~35s on large fleets (BOTFLEET-3R).
    public func visibleTranscript(forThread threadId: String, activeLeafId: String?) -> [Message] {
        let all = transcript(forThread: threadId)
        let branch: [Message]
        if supportsConversationBranches, let leafId = activeLeafId {
            let byId = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { _, newest in newest })
            if var current = byId[leafId] {
                var visible: [Message] = []
                var visited = Set<String>()
                while visited.insert(current.id).inserted {
                    visible.append(current)
                    guard let parentId = current.parentId, let parent = byId[parentId] else { break }
                    current = parent
                }
                branch = visible.reversed()
            } else {
                branch = all
            }
        } else {
            branch = all
        }
        let pending = pendingQueued[threadId] ?? []
        guard !pending.isEmpty else { return branch }
        let queued = pending.map { entry -> Message in
            var message = Message(id: entry.queueId, role: .user, kind: .text, at: entry.at)
            message.text = entry.text
            message.queueId = entry.queueId
            message.queued = entry.queued ? true : nil
            return message
        }
        return branch + queued
    }

    public mutating func rememberPendingQueued(
        threadId: String,
        queueId: String,
        text: String,
        rawText: String? = nil,
        attachments: [PendingChatAttachment] = []
    ) {
        rememberPendingSend(
            threadId: threadId,
            id: queueId,
            text: text,
            queued: true,
            rawText: rawText,
            attachments: attachments
        )
    }

    /// Show the user's own line immediately.  Idle sends stay until the
    /// matching user `message` frame lands; busy 202s stay until drain.
    @discardableResult
    public mutating func rememberPendingSend(
        threadId: String,
        id: String,
        text: String,
        queued: Bool,
        rawText: String? = nil,
        attachments: [PendingChatAttachment] = [],
        delivery: QueuedSend.Delivery? = nil,
        clientNonce: String? = nil
    ) -> QueuedSend? {
        if queued, takeConsumedQueueId(id, threadId: threadId) {
            return nil
        }
        var list = pendingQueued[threadId] ?? []
        guard !list.contains(where: { $0.queueId == id }) else { return nil }
        let entry = QueuedSend(
            queueId: id,
            text: text,
            rawText: rawText,
            attachments: attachments,
            queued: queued,
            delivery: delivery,
            clientNonce: clientNonce
        )
        list.append(entry)
        pendingQueued[threadId] = list
        return entry
    }

    /// Swap a local pending id for the 202 `queueId` so drain can retire it.
    /// Point an idle pending row at the durable ID the host stored the
    /// prompt under, without marking it queued: the row retires when the
    /// echoed prompt with that ID lands in the transcript.
    public mutating func rekeyPendingSend(threadId: String, from localId: String, to messageId: String) {
        if transcript(forThread: threadId).contains(where: { $0.role == .user && $0.id == messageId }) {
            cancelPendingQueued(threadId: threadId, queueId: localId)
            return
        }
        var list = pendingQueued[threadId] ?? []
        if let index = list.firstIndex(where: { $0.queueId == localId }) {
            list[index].queueId = messageId
            list[index].delivery = nil
            pendingQueued[threadId] = list
        }
    }

    public mutating func promotePendingSend(threadId: String, from localId: String, to queueId: String) {
        if takeConsumedQueueId(queueId, threadId: threadId)
            || transcript(forThread: threadId).contains(where: { $0.role == .user && $0.queueId == queueId }) {
            cancelPendingQueued(threadId: threadId, queueId: localId)
            return
        }
        var list = pendingQueued[threadId] ?? []
        if let index = list.firstIndex(where: { $0.queueId == localId }) {
            list[index].queueId = queueId
            list[index].queued = true
            list[index].delivery = nil
            pendingQueued[threadId] = list
        }
    }

    public mutating func markPendingSendUnconfirmed(threadId: String, id: String) {
        guard let index = pendingQueued[threadId]?.firstIndex(where: { $0.queueId == id }) else { return }
        pendingQueued[threadId]?[index].delivery = .unconfirmed
    }

    public mutating func consumePendingMatchingText(threadId: String, text: String) {
        let prev = pendingQueued[threadId] ?? []
        // Idle optimistic sends only.  Busy (202) chips must wait for their
        // queueId-tagged drain — same-text matching would steal an older
        // queued line when another client steers an identical prompt.
        guard let index = prev.firstIndex(where: {
            $0.text == text && !$0.queued && $0.delivery == nil && $0.clientNonce == nil
        }) else { return }
        var rest = prev
        rest.remove(at: index)
        if rest.isEmpty { pendingQueued.removeValue(forKey: threadId) }
        else { pendingQueued[threadId] = rest }
    }

    public mutating func consumePendingQueued(threadId: String, queueId: String) {
        let prev = pendingQueued[threadId] ?? []
        let rest = prev.filter { $0.queueId != queueId }
        if rest.count == prev.count {
            consumedQueueIds[threadId, default: []].insert(queueId)
            return
        }
        if rest.isEmpty { pendingQueued.removeValue(forKey: threadId) }
        else { pendingQueued[threadId] = rest }
    }

    private mutating func takeConsumedQueueId(_ queueId: String, threadId: String) -> Bool {
        guard consumedQueueIds[threadId]?.remove(queueId) != nil else { return false }
        if consumedQueueIds[threadId]?.isEmpty == true { consumedQueueIds.removeValue(forKey: threadId) }
        return true
    }

    public mutating func cancelPendingQueued(threadId: String, queueId: String) {
        let prev = pendingQueued[threadId] ?? []
        let rest = prev.filter { $0.queueId != queueId }
        if rest.isEmpty { pendingQueued.removeValue(forKey: threadId) }
        else { pendingQueued[threadId] = rest }
    }

    public func bot(_ id: String) -> Bot? {
        bots.first { $0.id == id }
    }

    /// The thread open for reading on this bot, when it is not the active
    /// one. Nil on the active thread, for an unknown bot, and for a thread
    /// the bot does not own — a pin that outlived its task reads as no pin.
    public func viewingThreadId(forBotId botId: String) -> String? {
        guard viewedBotId == botId, let threadId = viewedThreadId else { return nil }
        guard let bot = bot(botId), bot.threadId != threadId,
              bot.tasks?.contains(where: { $0.threadId == threadId }) == true
        else { return nil }
        return threadId
    }

    /// Open a thread for reading without making it the execution target.
    /// `nil` (or the bot's active thread) returns to the active thread.
    /// Returns whether the caller should fetch the first page: true only on
    /// a cache miss, so concurrent opens share one request.
    /// Drop the pin for one bot, and the loading flag of the thread it
    /// pointed at — a cleared pin must never leave a fetch flag behind
    /// that blocks the next open from fetching.
    private mutating func clearViewedThread(forBotId botId: String) {
        if viewedBotId == botId {
            if let viewed = viewedThreadId { loadingThread.removeValue(forKey: viewed) }
            viewedBotId = nil
            viewedThreadId = nil
        }
    }

    @discardableResult
    public mutating func viewThread(botId: String, threadId: String?) -> Bool {
        hydrationRevision &+= 1
        guard let threadId, let bot = bot(botId) else {
            clearViewedThread(forBotId: botId)
            return false
        }
        // The active thread needs no pin and no fetch: it already lives on
        // the bot. A thread the bot does not own is never opened.
        if threadId == bot.threadId {
            clearViewedThread(forBotId: botId)
            return false
        }
        guard bot.tasks?.contains(where: { $0.threadId == threadId }) == true else { return false }
        viewedBotId = botId
        viewedThreadId = threadId
        // Only a fetched first page counts as held. Frames that landed on
        // a retained thread before any open are buffered, not loaded, so
        // opening it later still fetches full history; an unopened one
        // always does.
        guard loadedThread[threadId] != true else { return false }
        if loadingThread[threadId] == true { return false }
        loadingThread[threadId] = true
        return true
    }

    /// Merge a viewed thread's first page into the pages already held.
    /// Frames that landed while the page was in flight are newer than
    /// anything the page holds; they are kept after the page.
    public mutating func threadTranscriptLoaded(threadId: String, messages page: [Message], hasMore more: Bool?) {
        hydrationRevision &+= 1
        loadingThread.removeValue(forKey: threadId)
        loadedThread[threadId] = true
        if let existing = messages[threadId], !existing.isEmpty {
            let known = Set(page.map(\.id))
            let extras = existing.filter { !known.contains($0.id) }
            messages[threadId] = page + extras
        } else {
            messages[threadId] = page
        }
        if let more { hasMore[threadId] = more }
        reconcilePendingSends(with: page, threadId: threadId)
    }

    /// Drop the loading flag when the first page fails. The pin stays, so
    /// reopening the thread retries the fetch.
    public mutating func threadTranscriptFailed(threadId: String) {
        hydrationRevision &+= 1
        loadingThread.removeValue(forKey: threadId)
    }

    public func bot(forThread threadId: String) -> Bot? {
        bots.first { $0.threadId == threadId || $0.tasks?.contains(where: { $0.threadId == threadId }) == true }
    }

    public func room(forThread threadId: String) -> Room? {
        rooms.first { $0.threadId == threadId }
    }

    /// Whether the harness would refuse to create, switch, rename or delete one
    /// of this room's tasks right now (`channelTaskBlocked` in
    /// server/index.ts): a turn is running, or a request is waiting on an
    /// answer.  Only the open thread's transcript is loaded here, so a request
    /// waiting in another task still answers 409 — and the harness's own
    /// sentence reaches the person.
    public func roomTaskChangesBlocked(_ room: Room) -> Bool {
        room.isWorking || transcript(forThread: room.threadId).contains { $0.card?.isPending == true }
    }

    /// Every unanswered approval or question, newest first. This is the
    /// screen the whole companion exists for.
    public var pendingApprovals: [(threadId: String, message: Message)] {
        // Read on every chat-list render, so it must stay cheap: resolve each
        // bot's leaf from the bot we are already iterating (no per-thread
        // `bot(forThread:)` scan or Bot copy), and skip the branch walk for
        // threads holding no pending card at all — queued sends never do.
        var out: [(threadId: String, message: Message)] = []
        func collect(_ threadId: String, activeLeafId: String?) {
            guard transcript(forThread: threadId).contains(where: { $0.card?.isPending == true }) else { return }
            for message in visibleTranscript(forThread: threadId, activeLeafId: activeLeafId)
            where message.card?.isPending == true {
                out.append((threadId: threadId, message: message))
            }
        }
        for bot in bots { collect(bot.threadId, activeLeafId: bot.activeLeafId) }
        for room in rooms { collect(room.threadId, activeLeafId: nil) }
        return out.sorted { $0.message.at > $1.message.at }
    }

    /// Chats worth a badge.
    public var unreadCount: Int {
        bots.filter { $0.unread && $0.hidden != true }.count + rooms.filter(\.unread).count
    }

    // MARK: - Hydrating

    /// Refresh the roster from a `GET /api/bots` response, merging its
    /// message page into whatever scrollback each thread already holds
    /// rather than discarding it.
    ///
    /// The harness has no wire concept yet of "this thread's history was
    /// reset", so the one hard signal a hydrate carries today is a thread
    /// disappearing from the roster entirely — a deleted bot or room really
    /// is gone, and its scrollback goes with it.  Every thread that is
    /// still present merges: wiping ten pages of scrollback a person
    /// already paged in, just because a foreground refresh re-fetched the
    /// newest 50 messages, was the bug (IO12).
    public mutating func hydrate(_ fleet: Fleet) {
        hydrationRevision &+= 1
        rosterRevision = hydrationRevision
        roomEditRevisions.removeAll()
        bots = fleet.bots
        rooms = fleet.groups
        supportsConversationBranches = !fleet.usesChronologicalTranscript
        let liveThreadIds = Set(fleet.bots.map(\.threadId) + fleet.groups.map(\.threadId))
        // A pin that outlived its task reads as no pin everywhere else
        // (`viewingThreadId(forBotId:)` refuses threads the owner bot no
        // longer lists), so the hydrate drops it instead of leaking it past
        // the conversation — with its cached page, exactly like the
        // bot-frame prune. A pin on a thread that is active again needs no
        // pin: the merge below owns that transcript.
        if let viewed = viewedThreadId, let owner = viewedBotId {
            if liveThreadIds.contains(viewed) {
                viewedBotId = nil
                viewedThreadId = nil
            } else if fleet.bots.first(where: { $0.id == owner })?.tasks?.contains(where: { $0.threadId == viewed }) != true {
                viewedBotId = nil
                viewedThreadId = nil
                messages.removeValue(forKey: viewed)
                hasMore.removeValue(forKey: viewed)
                loadingThread.removeValue(forKey: viewed)
                loadedThread.removeValue(forKey: viewed)
            }
        }
        for staleThreadId in Array(messages.keys) where !liveThreadIds.contains(staleThreadId) {
            // A hydrate replaces every active transcript from the server; a
            // viewed retained thread keeps its page instead of refetching it.
            // The pin above already guarantees the viewed thread is still
            // owned, so this skip can no longer outlive the conversation.
            if staleThreadId == viewedThreadId { continue }
            messages.removeValue(forKey: staleThreadId)
            hasMore.removeValue(forKey: staleThreadId)
            // A dropped page must never leave its fetch flag behind: the
            // next open would read the stale flag as a page still in flight
            // and return without fetching, pinning a thread that loads never.
            loadingThread.removeValue(forKey: staleThreadId)
            loadedThread.removeValue(forKey: staleThreadId)
        }
        for bot in fleet.bots {
            mergeHydratedPage(bot.messages, hasMore: bot.hasMore, threadId: bot.threadId)
        }
        for room in fleet.groups {
            mergeHydratedPage(room.messages, hasMore: room.hasMore, threadId: room.threadId)
        }
        // A send already acknowledged as live can match the returning text.
        // Queued, awaiting, and unconfirmed sends need exact receipt evidence.
        for threadId in Array(pendingQueued.keys) {
            reconcilePendingSends(with: messages[threadId] ?? [], threadId: threadId, matchConfirmedText: true)
        }
    }

    private mutating func reconcilePendingSends(
        with page: [Message], threadId: String, matchConfirmedText: Bool = false
    ) {
        guard let pending = pendingQueued[threadId], !page.isEmpty else { return }
        let userMessages = page.filter { $0.role == .user }
        let queueIDs = Set(userMessages.compactMap(\.queueId))
        let userIDs = Set(userMessages.map(\.id))
        let nonces = Set(userMessages.compactMap(\.clientNonce))
        let userTexts = matchConfirmedText ? Set(userMessages.filter { $0.clientNonce == nil }.compactMap(\.text)) : []
        for entry in pending where queueIDs.contains(entry.queueId)
            || userIDs.contains(entry.queueId)
            || entry.clientNonce.map(nonces.contains) == true
            || (entry.clientNonce == nil && !entry.queued && entry.delivery == nil && userTexts.contains(entry.text)) {
            cancelPendingQueued(threadId: threadId, queueId: entry.queueId)
        }
    }

    /// Merge one hydrated page into a thread's held scrollback instead of
    /// discarding pages already paged in.  Overlapping ids take the fresh
    /// copy — the harness may have patched a message since the last
    /// hydrate — and the saved scrollback survives, oldest pages included.
    ///
    /// `nil` means the response carried no messages for this thread at all
    /// (a bot/room with nothing loaded yet); never treat that as "empty",
    /// or a payload shape that omits the field would erase scrollback for
    /// no reason.
    private mutating func mergeHydratedPage(
        _ page: [Message]?, hasMore newHasMore: Bool?, threadId: String, pendingNativeApprovals: Set<Data>? = nil
    ) {
        guard let page else { return }
        let observed = pendingNativeApprovals ?? pendingNativeApprovalIDs(forThread: threadId)
        reconcileNativeApprovals(forThread: threadId, observed: observed, latest: page)
        let existing = messages[threadId] ?? []
        guard !existing.isEmpty else {
            messages[threadId] = page
            hasMore[threadId] = newHasMore ?? false
            return
        }
        var byId = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        for message in page { byId[message.id] = message }
        messages[threadId] = byId.values.sorted {
            $0.at == $1.at ? $0.id < $1.id : $0.at < $1.at
        }
        // Only let the fresh page's `hasMore` win when it actually describes
        // the whole held scrollback.  A person who already paged further
        // back than this window resolved that boundary themselves; a
        // 50-message re-hydrate must not un-learn it.
        let existingOldest = existing.lazy.filter { !$0.isNativeApprovalProjection }.map(\.at).min()
            ?? .greatestFiniteMagnitude
        let freshOldest = page.lazy.filter { !$0.isNativeApprovalProjection }.map(\.at).min()
            ?? .greatestFiniteMagnitude
        if existingOldest >= freshOldest {
            hasMore[threadId] = newHasMore ?? false
        }
    }

    /// Apply an asynchronous snapshot only while it is still the newest
    /// source of truth.  Live frames folded during the fetch win instead.
    @discardableResult
    public mutating func hydrate(_ fleet: Fleet, ifUnchangedSince token: HydrationToken) -> Bool {
        guard hydrationStateID == token.stateID, hydrationRevision == token.revision else { return false }
        hydrate(fleet)
        return true
    }

    // MARK: - Background jobs

    /// Replace one conversation's jobs.  An empty set removes the entry, so a
    /// thread with nothing to show has no pill.
    public mutating func setJobs(_ jobs: [JobSnapshot], forThread threadId: String) {
        if jobs.isEmpty {
            jobsByThread.removeValue(forKey: threadId)
        } else {
            jobsByThread[threadId] = jobs
        }
    }

    /// One job by id, wherever it lives.  A single lookup in an index kept in
    /// step with `jobsByThread`, so a screen that watches one job does not
    /// scan every conversation on each redraw.
    public func job(id: String) -> JobSnapshot? {
        jobIndex[id]
    }

    /// Replace every conversation's jobs with what `GET /api/jobs` answered.
    /// Separate from `hydrate(_:)`: jobs ride their own request, and a failed
    /// jobs read must not make a good fleet snapshot look like it failed.
    public mutating func hydrateJobs(_ jobs: [JobSnapshot]) {
        var next: [String: [JobSnapshot]] = [:]
        for job in jobs {
            next[job.threadId, default: []].append(job)
        }
        jobsByThread = next
    }

    /// Prepend an older page fetched for scrollback.
    public mutating func prepend(_ page: ThreadPage, toThread threadId: String) {
        hydrationRevision &+= 1
        let existing = messages[threadId] ?? []
        let known = Set(existing.map(\.id))
        let combined = page.messages.filter { !known.contains($0.id) } + existing
        if existing.first?.isNativeApprovalProjection == true {
            // The older database page may contain rows on both sides of the
            // approval, so keep the card in chronological position.
            messages[threadId] = combined.sorted { $0.at == $1.at ? $0.id < $1.id : $0.at < $1.at }
        } else {
            messages[threadId] = combined
        }
        hasMore[threadId] = page.hasMore ?? false
        reconcilePendingSends(with: page.messages, threadId: threadId)
    }

    /// Merge a search landing window into the pages already held.
    public mutating func merge(_ page: ThreadPage, intoThread threadId: String) {
        hydrationRevision &+= 1
        var byId = Dictionary(
            uniqueKeysWithValues: (messages[threadId] ?? []).map { ($0.id, $0) }
        )
        for message in page.messages { byId[message.id] = message }
        messages[threadId] = byId.values.sorted {
            $0.at == $1.at ? $0.id < $1.id : $0.at < $1.at
        }
        if let more = page.hasMore { hasMore[threadId] = more }
        reconcilePendingSends(with: page.messages, threadId: threadId)
    }

    /// Refresh the newest window without discarding the scrollback boundary.
    public mutating func mergeLatestPage(
        _ page: ThreadPage, intoThread threadId: String,
        pendingNativeApprovals: Set<Data>? = nil, approvalsIfUnchangedSince token: HydrationToken? = nil
    ) {
        let acceptsPending = supportsConversationBranches || token.map { $0 == hydrationToken } != false
        let rows = acceptsPending ? page.messages : page.messages.filter {
            !$0.isNativeApprovalProjection || $0.card?.isPending != true
        }
        hydrationRevision &+= 1
        mergeHydratedPage(
            rows, hasMore: page.hasMore ?? hasMore[threadId], threadId: threadId,
            pendingNativeApprovals: acceptsPending ? pendingNativeApprovals : []
        )
        reconcilePendingSends(with: page.messages, threadId: threadId)
    }

    /// Whether the conversation keeps branches.  A fleet that reports one
    /// chronological transcript has no versions to switch between, so the
    /// controls that move between them stay off.
    public var conversationBranchesSupported: Bool { supportsConversationBranches }

    /// The host's busy flag and this thread's queue gate branch actions.
    /// Cached deltas can outlive a reconnect.
    public func isConversationActionIdle(for bot: Bot) -> Bool {
        bot.busy != true && pendingQueued[bot.threadId]?.isEmpty != false
    }

    /// Turn-starter alternatives created by edit-and-retry or Regenerate,
    /// oldest first.  A turn starter is a person's "user" message OR an
    /// auto-delivered routine/webhook/resource instruction stored as
    /// "system" — Regenerate forks either role, so both need their
    /// siblings reachable through the version controls.
    public func versions(of message: Message, inThread threadId: String) -> [Message] {
        guard supportsConversationBranches, message.role == .user || message.role == .system,
              message.kind == .text else { return [] }
        return transcript(forThread: threadId)
            .filter { $0.role == message.role && $0.kind == .text && $0.parentId == message.parentId }
            .sorted { $0.at == $1.at ? $0.id < $1.id : $0.at < $1.at }
    }

    // MARK: - Folding

    public mutating func apply(_ streamFrame: StreamFrame) {
        apply(streamFrame.frame)
    }

    public mutating func apply(_ frame: Frame) {
        switch frame {
        case .message, .messagePatch, .thread, .bot, .botDeleted, .room, .roomDeleted:
            hydrationRevision &+= 1
        case let .runtime(event) where event.type == RuntimeEvent.nativeBotProfileChanged && event.nativeBotProfile != nil:
            hydrationRevision &+= 1
        case .hello, .notify, .screen, .computer, .config, .instances, .runtime, .updateStatus, .jobs, .unknown:
            break
        }
        switch frame {
        case .hello:
            // A hello describes the server's latest position, not one this
            // client has folded. Session commits it only after a cold
            // hydration succeeds; resumed streams advance frame by frame.
            break

        case let .message(threadId, message):
            let inserted = append(message, to: threadId)
            if message.role == .user {
                let previousCount = pendingQueued[threadId]?.count
                if let queueId = message.queueId, !queueId.isEmpty {
                    consumePendingQueued(threadId: threadId, queueId: queueId)
                }
                reconcilePendingSends(with: [message], threadId: threadId)
                if inserted, message.queueId == nil, message.clientNonce == nil,
                   previousCount == pendingQueued[threadId]?.count, let text = message.text {
                    consumePendingMatchingText(threadId: threadId, text: text)
                }
            }
            if supportsConversationBranches, let index = bots.firstIndex(where: { $0.threadId == threadId }) {
                bots[index].activeLeafId = message.id
            }
            if inserted, supportsConversationBranches,
               let index = rooms.firstIndex(where: { $0.threadId.utf8.elementsEqual(threadId.utf8) }),
               rooms[index].supportsScopedRoomReplies == true {
                rooms[index].activeLeafId = message.id
            }
            // A settled reply supersedes whatever was streaming into it.
            // Without this the live bubble survives alongside the real one:
            // the tail renders below any card or chip that settled next, and
            // the next block's deltas append onto the duplicated tail
            // instead of starting fresh. The desktop client learned this the
            // hard way; no reason to learn it twice.
            if message.role == .bot, message.kind == .text {
                clearStream(threadId)
            }

        case let .messagePatch(threadId, message):
            var thread = messages[threadId] ?? []
            if let index = thread.firstIndex(where: { $0.id == message.id }) {
                thread[index] = message
                messages[threadId] = thread
            } else {
                // a patch for something we never saw — the append is more
                // useful than dropping it, and dedupes on id anyway
                append(message, to: threadId)
            }
            reconcilePendingSends(with: [message], threadId: threadId)

        case let .thread(threadId, activeLeafId):
            if supportsConversationBranches, let index = bots.firstIndex(where: { $0.threadId == threadId }) {
                bots[index].activeLeafId = activeLeafId
            }
            if supportsConversationBranches, let index = rooms.firstIndex(where: { $0.threadId.utf8.elementsEqual(threadId.utf8) }),
               rooms[index].supportsScopedRoomReplies == true {
                rooms[index].activeLeafId = activeLeafId
            }
            // A branch switch changes which in-flight tail is meaningful.
            // Keeping the old branch's partial answer below the new leaf is
            // indistinguishable from the bot replying on the wrong branch.
            clearStream(threadId)

        case let .bot(bot):
            // Ordinary frames omit messages and must preserve the transcript.
            // Task switches deliberately include the new task's transcript;
            // that is authoritative and must replace the previous context.
            if let index = bots.firstIndex(where: { $0.id == bot.id }) {
                var merged = bot
                let previous = bots[index]
                if let replacement = bot.messages {
                    messages[bot.threadId] = replacement
                    hasMore[bot.threadId] = bot.hasMore ?? false
                    merged.messages = replacement
                    reconcilePendingSends(with: replacement, threadId: bot.threadId)
                    clearStream(previous.threadId)
                    if previous.threadId != bot.threadId { clearStream(bot.threadId) }
                } else {
                    merged.messages = previous.messages
                    merged.activeLeafId = bot.activeLeafId ?? previous.activeLeafId
                }
                bots[index] = merged
                // The pin points at a thread; the active thread just moved, so
                // the pin is stale. A viewed thread that the bot no longer
                // lists has no readable future, so its cached page goes with
                // it instead of outliving the conversation.
                if viewedBotId == bot.id, let viewed = viewedThreadId {
                    let tasks = merged.tasks ?? previous.tasks
                    if merged.threadId != previous.threadId || merged.threadId == viewed {
                        viewedBotId = nil
                        viewedThreadId = nil
                    } else if let tasks, !tasks.contains(where: { $0.threadId == viewed }) {
                        viewedBotId = nil
                        viewedThreadId = nil
                        messages.removeValue(forKey: viewed)
                        hasMore.removeValue(forKey: viewed)
                        loadingThread.removeValue(forKey: viewed)
                        loadedThread.removeValue(forKey: viewed)
                    }
                }
            } else {
                bots.append(bot)
                if messages[bot.threadId] == nil {
                    messages[bot.threadId] = bot.messages ?? []
                }
                if let page = bot.messages { reconcilePendingSends(with: page, threadId: bot.threadId) }
            }

        case let .botDeleted(botId):
            if let index = bots.firstIndex(where: { $0.id == botId }) {
                let threadId = bots[index].threadId
                messages.removeValue(forKey: threadId)
                hasMore.removeValue(forKey: threadId)
                // Everything else keyed by this bot goes too. A deleted bot
                // whose live text survives is a thread that keeps "typing"
                // with nothing to type into, and a retained screen frame is
                // hundreds of kilobytes of a desktop nobody can look at any
                // more — held for as long as the app runs, because deletion
                // was the last event that could ever mention this id.
                clearStream(threadId)
                clearScreen(botId)
                jobsByThread.removeValue(forKey: threadId)
                // A viewed retained thread dies with its bot: the pin and its
                // cached page go too, like the active transcript above.
                if viewedBotId == botId, let viewed = viewedThreadId {
                    messages.removeValue(forKey: viewed)
                    hasMore.removeValue(forKey: viewed)
                    loadingThread.removeValue(forKey: viewed)
                    loadedThread.removeValue(forKey: viewed)
                    viewedBotId = nil
                    viewedThreadId = nil
                }
                bots.remove(at: index)
            }

        case let .room(room):
            if let index = rooms.firstIndex(where: { $0.id == room.id }) {
                var merged = room
                let previous = rooms[index]
                if !HostedRoomChange.rename(previous.name).isCurrent(in: room, original: previous) ||
                    !HostedRoomChange.responder(previous.defaultResponder).isCurrent(in: room, original: previous) {
                    roomEditRevisions[room.id] = hydrationRevision
                }
                if previous.threadId != room.threadId, let replacement = room.messages {
                    // A channel task was created, switched to, or deleted down
                    // to another one.  The room names a different thread now,
                    // and the answer to that call carries its transcript, which
                    // is authoritative — same as a bot's task switch above.
                    // An ordinary frame keeps the transcript it already has.
                    messages[room.threadId] = replacement
                    hasMore[room.threadId] = room.hasMore ?? false
                    merged.messages = replacement
                    reconcilePendingSends(with: replacement, threadId: room.threadId)
                    clearStream(previous.threadId)
                    clearStream(room.threadId)
                } else if previous.threadId == room.threadId {
                    merged.messages = previous.messages
                }
                // A frame that moved the room to another thread without
                // carrying its transcript leaves `merged.messages` empty
                // rather than naming the old thread's messages as the new one's.
                rooms[index] = merged
            } else {
                roomEditRevisions[room.id] = hydrationRevision
                rooms.append(room)
                if messages[room.threadId] == nil {
                    messages[room.threadId] = room.messages ?? []
                }
                if let page = room.messages { reconcilePendingSends(with: page, threadId: room.threadId) }
            }

        case let .roomDeleted(groupId):
            roomEditRevisions.removeValue(forKey: groupId)
            if let index = rooms.firstIndex(where: { $0.id == groupId }) {
                let threadId = rooms[index].threadId
                messages.removeValue(forKey: threadId)
                hasMore.removeValue(forKey: threadId)
                // Same reasoning as a deleted bot: the thread is gone, so the
                // half-written reply streaming into it has nowhere to land.
                clearStream(threadId)
                jobsByThread.removeValue(forKey: threadId)
                rooms.remove(at: index)
            }

        case let .notify(notification):
            notifications.append(notification)
            if notifications.count > 100 {
                notifications.removeFirst(notifications.count - 100)
            }

        case let .runtime(event):
            apply(runtime: event)

        case let .screen(botId, png, mime):
            screens[botId] = ScreenFrame(png: png, mime: mime)

        case let .updateStatus(status):
            macUpdateStatus = status

        case let .jobs(threadId, jobs):
            setJobs(jobs, forThread: threadId)

        // Nothing to fold: config and provisioning state are not part of
        // this client's job yet.
        case .computer, .config, .instances, .unknown:
            break
        }
    }

    /// Live text, before the server has settled it into a `Message`.
    ///
    /// The harness folds provider events into settled messages and also
    /// relays the raw deltas, so a client can have the reply as it is typed
    /// and the authoritative record when the turn ends. Rendering only the
    /// settled message — which is what this did until now — means a long
    /// answer looks like nothing is happening for thirty seconds.
    public mutating func apply(nativeBotProfile profile: NativeBotProfile) {
        guard let index = bots.firstIndex(where: { $0.id.utf8.elementsEqual(profile.id.utf8) }) else { return }
        bots[index] = profile.applying(to: bots[index])
    }

    private mutating func apply(runtime event: RuntimeEvent) {
        switch event.type {
        case RuntimeEvent.nativeBotProfileChanged:
            if let profile = event.nativeBotProfile { apply(nativeBotProfile: profile) }
        case "content.delta":
            guard let delta = event.delta, !delta.isEmpty else { return }
            switch event.streamKind {
            case "assistant_text":
                streaming[event.threadId, default: ""] += delta
            case "reasoning_text":
                reasoning[event.threadId, default: ""] += delta
                reasoningWindows[event.threadId, default: ReasoningWindow()].append(delta)
            default:
                // an unknown stream kind is not ours to guess at; dropping it
                // is better than showing thinking as if it were the answer
                break
            }
        case "turn.completed", "turn.failed", "turn.aborted":
            clearStream(event.threadId)
        default:
            break
        }
    }

    /// Forget a bot's screen. Called when the panel closes, so the next one
    /// opens on a live frame rather than on however the desktop looked when
    /// it was last watched.
    public mutating func clearScreen(_ botId: String) {
        screens.removeValue(forKey: botId)
    }

    /// Drop a thread's live text. The settled message that triggers this
    /// already contains every token it held.
    public mutating func clearStream(_ threadId: String) {
        streaming.removeValue(forKey: threadId)
        reasoning.removeValue(forKey: threadId)
        reasoningWindows.removeValue(forKey: threadId)
    }

    /// Append, unless we already hold it. Replaying a resumed stream can
    /// legitimately deliver a message twice — the cursor is the last frame
    /// *received*, and a frame in flight when the socket dropped arrives
    /// again on reconnect.
    @discardableResult
    private mutating func append(_ message: Message, to threadId: String) -> Bool {
        var thread = messages[threadId] ?? []
        if let index = thread.firstIndex(where: { $0.id == message.id }) {
            thread[index] = message
            messages[threadId] = thread
            return false
        }
        thread.append(message)
        messages[threadId] = thread
        return true
    }
}

extension CompanionState {
    /// Commit an authoritative cursor after a cold hydration succeeds.
    public mutating func resetCursor(_ cursor: String) {
        self.cursor = cursor
    }

    /// Advance the cursor to a frame's sequence, keeping the stream id.
    ///
    /// The cursor is `<streamId>:<seq>` and opaque to us except for this:
    /// the id half must be carried forward, because it is what stops the
    /// server replaying a previous run's frames into our state.
    public mutating func advance(to seq: Int?) {
        guard let seq, let cursor, let streamId = cursor.split(separator: ":").first else { return }
        self.cursor = "\(streamId):\(seq)"
    }
}

private extension Message {
    var isNativeApprovalProjection: Bool {
        guard role == .bot, kind == .options, let requestID = card?.requestId,
              UUID(uuidString: requestID) != nil else { return false }
        return id.utf8.elementsEqual("native-approval-\(requestID)".utf8)
    }
}
