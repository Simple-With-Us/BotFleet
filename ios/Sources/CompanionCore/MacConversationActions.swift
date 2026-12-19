// Per-message conversation actions for the native Mac app: emoji reactions,
// version switching, editing a message, regenerating a reply and retrying a
// failed turn.
//
// The phone already ships reactions and version switching (ios/App/ChatView.swift)
// and both go through the CompanionCore client calls, so the Mac app reuses
// those wire calls instead of forking a second one.  What lives here is the
// part that decides WHICH actions a message offers -- the rules, not the
// buttons -- so the rules can be unit-tested without an app or a harness.
//
// Reactions also have a local SQLite path.  The paired routes remain:
//   - POST /api/threads/:tid/messages/:mid/reactions toggles a reaction
//     and answers with the patched message.
//   - POST /api/bots/:bid/messages/:mid/edit forks the turn at that
//     message and runs it again, which is also how Regenerate and Retry work.
//   - POST /api/bots/:bid/active-branch moves the bot's visible branch.
//
// Editing, branching and rerunning are bot-level routes: they act on the
// bot's ACTIVE thread, so they only apply to that conversation and never to
// another one the window is only reading.

import Foundation

/// The reaction emoji the Mac app offers, the same five the phone offers.
public enum MacReactionChoice: String, CaseIterable, Equatable, Sendable {
    case thumbsUp = "\u{1F44D}"
    case heart = "\u{2764}\u{FE0F}"
    case laugh = "\u{1F602}"
    case celebrate = "\u{1F389}"
    case eyes = "\u{1F440}"

    /// The emoji itself, which is also the menu item's label.
    public var emoji: String { rawValue }
}

/// One reaction chip: the emoji, how many times it was used, and whether
/// this client is one of the people who used it.
public struct MacReactionGroup: Equatable, Identifiable, Sendable {
    public let emoji: String
    public let count: Int
    public let mine: Bool

    public init(emoji: String, count: Int, mine: Bool) {
        self.emoji = emoji
        self.count = count
        self.mine = mine
    }

    public var id: String { emoji }

    /// The chip's label: the emoji and its count.
    public var label: String { "\(emoji) \(count)" }
}

/// A local reaction writes the state implied by the original click, so a
/// retry of that click cannot toggle the reaction back.
public struct NativeDesktopReactionRequest: Sendable {
    public enum Owner: Sendable {
        case bot(String)
        case room(String)

        var id: String {
            switch self {
            case .bot(let id), .room(let id): return id
            }
        }
    }

    public let owner: Owner
    public let threadId: String
    public let message: Message
    public let emoji: String
    public let isPresent: Bool

    public init?(owner: Owner, threadId: String, message: Message, emoji: String) {
        guard [owner.id, threadId, message.id].allSatisfy({ !$0.isEmpty && !$0.utf8.contains(0) }),
              Self.canReact(to: message),
              !emoji.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              emoji.utf16.count <= 8,
              !emoji.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        self.owner = owner
        self.threadId = threadId
        self.message = message
        self.emoji = emoji
        isPresent = !(message.reactions ?? []).contains { Self.isOwnReaction($0, emoji: emoji) }
    }

    static func canReact(to message: Message) -> Bool {
        (message.kind == .text || message.kind == .options) && message.queued != true && message.queueId != message.id
    }

    public func matches(_ row: Message) -> Bool {
        row.id.utf8.elementsEqual(message.id.utf8) && Self.canReact(to: row)
            && row.kind == message.kind && row.role == message.role && row.at == message.at
            && Self.sameText(row.text, message.text) && Self.sameText(row.parentId, message.parentId)
    }

    func confirmsDesiredReaction(_ row: Message) -> Bool {
        (row.reactions ?? []).filter { Self.isOwnReaction($0, emoji: emoji) }.count == (isPresent ? 1 : 0)
    }

    /// Apply only this user's emoji to the displayed row.  Other reaction
    /// writes and message patches may already have reached the window.
    public func applyingReceipt(_ receipt: Message, to row: Message) -> Message? {
        guard matches(receipt), matches(row), confirmsDesiredReaction(receipt) else { return nil }
        var updated = row
        var reactions = row.reactions ?? []
        let target = reactions.firstIndex { Self.isOwnReaction($0, emoji: emoji) }
        reactions.removeAll { Self.isOwnReaction($0, emoji: emoji) }
        if let confirmed = receipt.reactions?.first(where: { Self.isOwnReaction($0, emoji: emoji) }) {
            reactions.insert(confirmed, at: target ?? reactions.endIndex)
        }
        updated.reactions = reactions.isEmpty ? nil : reactions
        return updated
    }

    private static func isOwnReaction(_ reaction: Reaction, emoji: String) -> Bool {
        reaction.by == "user" && reaction.emoji.utf8.elementsEqual(emoji.utf8)
    }

    private static func sameText(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return lhs.utf8.elementsEqual(rhs.utf8)
    }
}

enum NativeDesktopReactionError: LocalizedError, Equatable, Sendable {
    case unavailable
    case changed
    case invalidMetadata

    var errorDescription: String? {
        switch self {
        case .unavailable: return "This message is no longer available in this conversation."
        case .changed: return "This message changed.\u{00A0} Open its menu again to react."
        case .invalidMetadata: return "The message’s reactions could not be read."
        }
    }
}

/// The conversation actions one message can offer.
public enum MacConversationAction: Equatable, Sendable {
    /// Toggle one emoji reaction on the message.
    case toggleReaction(emoji: String)
    /// Switch the thread to the previous version of this turn.  The message
    /// id is the sibling to show, not the one already on screen.
    case previousVersion(messageId: String)
    /// Switch the thread to the next version of this turn.  The message id
    /// is the sibling to show, not the one already on screen.
    case nextVersion(messageId: String)
    /// Edit a message the person sent.  The text is the NEW text: the
    /// harness forks the turn from it and runs the turn again.
    case editMessage(text: String)
    /// Ask the bot to answer again.
    case regenerate
    /// Run a failed turn again.
    case retryTurn
    /// Copy an original plain prompt into an empty local draft.
    case reusePrompt

    /// The menu item's label.
    public var title: String {
        switch self {
        case .toggleReaction(let emoji):
            return emoji
        case .previousVersion:
            return "Previous Version"
        case .nextVersion:
            return "Next Version"
        case .editMessage:
            return "Edit Message"
        case .regenerate:
            return "Regenerate"
        case .retryTurn:
            return "Retry Turn"
        case .reusePrompt:
            return "Reuse Prompt"
        }
    }

    /// The hover text for the menu item or button.
    public var help: String {
        switch self {
        case .toggleReaction(let emoji):
            return "React with \(emoji)"
        case .previousVersion:
            return "Show the previous version of this turn"
        case .nextVersion:
            return "Show the next version of this turn"
        case .editMessage:
            return "Edit this message and run the turn again"
        case .regenerate:
            return "Ask the bot to answer again"
        case .retryTurn:
            return "Run this failed turn again"
        case .reusePrompt:
            return "Copy this prompt into your draft"
        }
    }
}

/// Keep the loaded siblings for version controls while drawing the selected branch.
public struct MacConversationProjection: Sendable {
    public let all: [Message]
    public let visible: [Message]
    public let supportsVersions: Bool
    public let missingActiveLeaf: String?
}

public extension CompanionState {
    func macConversationProjection(for threadId: String) -> MacConversationProjection {
        let all = transcript(forThread: threadId)
        let activeBot = bots.first { $0.threadId.utf8.elementsEqual(threadId.utf8) }
        // Old hosts and imported linear histories can have an active id without
        // any parent links. A list of those rows cannot identify sibling versions.
        let supportsVersions = conversationBranchesSupported && activeBot != nil && all.contains { $0.parentId != nil }
        guard supportsVersions, let leaf = activeBot?.activeLeafId else {
            return MacConversationProjection(all: all, visible: all, supportsVersions: false, missingActiveLeaf: nil)
        }
        guard all.contains(where: { $0.id.utf8.elementsEqual(leaf.utf8) }) else {
            return MacConversationProjection(all: all, visible: [], supportsVersions: true, missingActiveLeaf: leaf)
        }
        let visible = visibleTranscript(forThread: threadId, activeLeafId: leaf)
        // Mac displays queued sends in a separate composer strip.
        let settled = visible.dropLast(pendingQueued[threadId]?.count ?? 0)
        return MacConversationProjection(all: all, visible: Array(settled), supportsVersions: true, missingActiveLeaf: nil)
    }
}

public extension MacComposerDraft {
    var canAcceptReusedPrompt: Bool { text.isEmpty && attachments.isEmpty }
}

/// One empty-composer Up Arrow selection, bound to the displayed branch and visit.
public struct MacLastPrompt: Identifiable, Equatable, Sendable {
    public let id = UUID()
    public let target: MacComposerTarget
    public let visit: UUID
    public let messageID: String
    public let text: String
    public let leafID: String?
    public let edit: ScopedConversationActions.Action?
    private let source: Message
    private let draftRevision: UUID?

    public init?(
        target: MacComposerTarget, visit: UUID, draft: MacComposerDraft, state: CompanionState, draftRevision: UUID? = nil
    ) {
        guard draft.canAcceptReusedPrompt, draft.attachmentError == nil,
              case let .bot(botID) = target.destination,
              ScopedConversationActions.isID(botID), ScopedConversationActions.isID(target.threadId),
              let bot = state.bot(botID), bot.id.utf8.elementsEqual(botID.utf8),
              bot.threadId.utf8.elementsEqual(target.threadId.utf8),
              !bot.isOff, bot.hidden != true, state.isConversationActionIdle(for: bot),
              state.viewingThreadId(forBotId: botID) == nil,
              !MacThreadArchive.isArchived(threadId: target.threadId, of: bot),
              state.bots.filter({ $0.id == botID || $0.threadId == target.threadId }).count == 1,
              !state.bots.contains(where: {
                  $0.id != botID && ($0.tasks ?? []).contains(where: { $0.threadId == target.threadId })
              }),
              !state.rooms.contains(where: { $0.threadId == target.threadId }),
              state.streaming[target.threadId]?.isEmpty != false, state.reasoning[target.threadId]?.isEmpty != false,
              bot.activeLeafId == nil || state.conversationBranchesSupported,
              let visible = state.confirmedVisibleTranscript(forThread: target.threadId, activeLeafId: bot.activeLeafId),
              let row = visible.last(where: { ($0.role == .user || $0.role == .system) && $0.kind == .text }),
              row.role == .user, row.replyToId == nil, row.from == nil, row.queueId == nil,
              ScopedConversationActions.isID(row.id), !ScopedConversationActions.hasAttachmentPayload(row),
              state.transcript(forThread: target.threadId).filter({ $0.id == row.id }).count == 1
        else { return nil }

        let context = MacConversationActionContext(
            message: row, threadId: target.threadId, transcript: visible, bot: bot,
            canWrite: target.address.host != .nativeThisMac, canReuseLocalPrompt: true
        )
        guard let original = context.reusablePrompt else { return nil }
        if target.address.host == .nativeThisMac {
            // Local reuse fills the draft and never forks or sends a turn.
            edit = nil
        } else {
            guard context.canEdit, bot.supportsScopedConversationActions == true,
                  state.conversationBranchesSupported, let leaf = bot.activeLeafId,
                  let branch = ScopedConversationActions.Branch(visible: visible, expectedLeafID: leaf),
                  let action = branch.edit(row.id) else { return nil }
            edit = action
        }
        self.target = target
        self.visit = visit
        self.draftRevision = draftRevision
        source = row
        messageID = row.id
        text = original
        leafID = bot.activeLeafId
    }

    /// The request ID belongs to one presentation and is excluded from revalidation.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.target == rhs.target && lhs.visit == rhs.visit && lhs.draftRevision == rhs.draftRevision
            && lhs.leafID.map({ Data($0.utf8) }) == rhs.leafID.map({ Data($0.utf8) })
            && lhs.edit == rhs.edit && lhs.matchesSource(rhs.source)
    }

    public func matchesSource(_ row: Message) -> Bool {
        row == source && row.id.utf8.elementsEqual(messageID.utf8)
            && row.text?.utf8.elementsEqual(text.utf8) == true
    }
}

/// Where a message sits among the sibling versions of its turn.
public struct MacVersionPosition: Equatable, Sendable {
    public let index: Int
    public let total: Int

    public init(index: Int, total: Int) {
        self.index = index
        self.total = total
    }

    /// The label the switcher shows, for example "2 of 3".
    public var label: String { "\(index + 1) of \(total)" }
}

/// The sibling versions of every turn starter in one transcript.
///
/// The versions of a turn are the other turn starters that share its
/// parent, so a transcript holds one group per parent.  The groups are built
/// once for a transcript and then read per message, so a transcript render
/// does not rescan and sort the whole transcript for every row it draws.
public struct MacVersionGroups: Equatable, Sendable {
    /// The turn starters, by the parent they share.
    private var groups: [String?: [Message]] = [:]

    public init(transcript: [Message]) {
        var grouped: [String?: [Message]] = [:]
        for row in transcript {
            guard row.role == .user || row.role == .system, row.kind == .text else { continue }
            grouped[row.parentId, default: []].append(row)
        }
        for (parent, rows) in grouped {
            groups[parent] = rows.sorted { $0.at == $1.at ? $0.id < $1.id : $0.at < $1.at }
        }
    }

    /// The sibling versions of one message, oldest first.
    ///
    /// The siblings of a turn share its parent and its role:{NB} a person's
    /// message and an auto-delivered instruction under one parent are two
    /// different things, not two versions of the same turn.
    public func versions(of message: Message) -> [Message] {
        guard message.role == .user || message.role == .system, message.kind == .text else { return [] }
        return (groups[message.parentId] ?? []).filter { $0.role == message.role }
    }
}

/// Everything the rules need to decide what one message offers.
///
/// The context is built from what the client already holds, so the rules
/// never reach for a client of their own and stay testable.
public struct MacConversationActionContext: Equatable, Sendable {
    /// The message the actions belong to.
    public var message: Message
    /// The thread the message is in.
    public var threadId: String
    /// The whole thread, not only the branch on screen: a sibling version
    /// can sit outside the branch the reader is looking at.
    public var transcript: [Message]
    /// Only the displayed branch can supply a mutation target.
    public var visibleTranscript: [Message]
    /// The bot whose ACTIVE thread is this one.  Nil for a room, and for a
    /// thread the window is only reading.
    public var bot: Bot?
    /// The harness can accept full conversation writes.
    public var canWrite: Bool
    /// An independent local capability that permits just a reaction.
    public var canWriteLocalReactions: Bool
    public var canReuseLocalPrompt: Bool
    /// False when the conversation keeps one chronological transcript and has
    /// no branches to switch between, which is what the state says for a
    /// fleet that reports a chronological transcript.
    public var supportsBranches: Bool
    /// The sibling versions of the whole transcript, indexed once.
    ///
    /// A caller that draws many rows of the same transcript builds this once
    /// and hands it to every context, so the versions of a turn are read
    /// from the index rather than rescanned and sorted per row.  Nil falls
    /// back to scanning the transcript, which is what a caller that has one
    /// message and no transcript wants.
    public var versionGroups: MacVersionGroups?

    public init(
        message: Message,
        threadId: String,
        transcript: [Message],
        bot: Bot?,
        canWrite: Bool,
        supportsBranches: Bool = true,
        versionGroups: MacVersionGroups? = nil,
        canWriteLocalReactions: Bool = false,
        visibleTranscript: [Message]? = nil,
        canReuseLocalPrompt: Bool = false
    ) {
        self.message = message
        self.threadId = threadId
        self.transcript = transcript
        self.visibleTranscript = visibleTranscript ?? transcript
        self.bot = bot
        self.canWrite = canWrite
        self.canWriteLocalReactions = canWriteLocalReactions
        self.canReuseLocalPrompt = canReuseLocalPrompt
        self.supportsBranches = supportsBranches
        self.versionGroups = versionGroups
    }

    // MARK: - Reading

    /// The bot is mid-turn.  The harness refuses every write here while it
    /// is, so the Mac app does not offer them either.
    public var isBusy: Bool { bot?.busy == true }

    /// The thread on screen is the bot's own conversation.  Editing,
    /// branching and rerunning are bot-level routes, so they apply to that
    /// conversation and to nothing else.
    public var isActiveThread: Bool {
        guard let bot else { return false }
        return bot.threadId == threadId
    }

    /// The reaction chips for this message.
    public var reactionGroups: [MacReactionGroup] {
        MacConversationActionContext.reactionGroups(for: message.reactions)
    }

    /// Groups reactions the way the phone does: by emoji, with a count and a
    /// flag for the reactions this client owns.  The harness records a
    /// person's reaction as "user", and every other one as the bot's id.
    public static func reactionGroups(for reactions: [Reaction]?) -> [MacReactionGroup] {
        guard let reactions, !reactions.isEmpty else { return [] }
        var groups: [MacReactionGroup] = []
        for (emoji, entries) in Dictionary(grouping: reactions, by: \.emoji) {
            groups.append(
                MacReactionGroup(
                    emoji: emoji,
                    count: entries.count,
                    mine: entries.contains { reaction in reaction.by == "user" }
                )
            )
        }
        return groups.sorted { $0.emoji < $1.emoji }
    }

    /// The sibling versions of this turn, oldest first.
    ///
    /// A conversation that keeps one chronological transcript has no
    /// branches, so it offers no versions to switch between.
    public var versions: [Message] {
        guard supportsBranches else { return [] }
        if let versionGroups { return versionGroups.versions(of: message) }
        return MacConversationActionContext.siblingVersions(of: message, in: transcript)
    }

    /// Mirrors `CompanionState.versions(of:inThread:)`: a turn starter is a
    /// person's message or an auto-delivered instruction, and its siblings
    /// are the other turn starters that share its parent.
    public static func siblingVersions(of message: Message, in transcript: [Message]) -> [Message] {
        guard message.role == .user || message.role == .system, message.kind == .text else { return [] }
        return transcript
            .filter { $0.role == message.role && $0.kind == .text && $0.parentId == message.parentId }
            .sorted { $0.at == $1.at ? $0.id < $1.id : $0.at < $1.at }
    }

    /// Where this message sits among its sibling versions, when it has any.
    public var versionPosition: MacVersionPosition? {
        let versions = versions
        guard versions.count > 1, let index = versions.firstIndex(where: { $0.id == message.id }) else { return nil }
        return MacVersionPosition(index: index, total: versions.count)
    }

    /// The sibling version before this one, when there is one.  The switcher
    /// moves the bot's visible branch to THIS message, so the action has to
    /// carry the sibling's id rather than the one already on screen.
    public var previousVersionTarget: Message? {
        guard let index = versionPosition?.index, index > 0 else { return nil }
        let versions = versions
        guard index - 1 < versions.count else { return nil }
        return versions[index - 1]
    }

    /// The sibling version after this one, when there is one.
    public var nextVersionTarget: Message? {
        guard let index = versionPosition?.index else { return nil }
        let versions = versions
        guard index + 1 < versions.count else { return nil }
        return versions[index + 1]
    }

    // MARK: - What each action needs

    /// Reactions are a write against the thread on screen, and a queued
    /// line has not landed yet, so it has nothing to react to.
    public var canReact: Bool {
        (canWrite && message.queued != true) || (canWriteLocalReactions && NativeDesktopReactionRequest.canReact(to: message))
    }

    /// Editing rewrites a message the person sent and runs the turn from
    /// there again.  The phone offers it on a person's own message and on an
    /// auto-delivered delegation instruction, and never on a webhook or an
    /// iMessage row: those were never written by the person.
    public var canEdit: Bool {
        guard canWrite, bot != nil, isActiveThread, !isBusy else { return false }
        guard message.kind == .text, message.recording == nil,
              message.queued != true, message.queueId != message.id else { return false }
        guard message.role == .user || (message.role == .system && message.automationSource == "delegation") else {
            return false
        }
        guard WebhookMessageView.parse(message.text) == nil else { return false }
        guard ImessageMessageView.parse(message.text) == nil else { return false }
        return true
    }

    /// The latest prompt preceding this reply or error on the visible branch.
    public var turnStarter: Message? {
        guard let index = visibleTranscript.firstIndex(where: { $0.id.utf8.elementsEqual(message.id.utf8) }) else {
            return nil
        }
        return visibleTranscript.prefix(index).last(where: Self.isTurnStarter)
    }

    private static func isTurnStarter(_ row: Message) -> Bool {
        (row.role == .user || row.role == .system) && row.kind == .text && row.queued != true && row.queueId != row.id
    }

    /// A rerun needs a turn starter with text to fork.
    public var canRerun: Bool {
        guard let starter = turnStarter, starter.recording == nil, let text = starter.text else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The newest bot reply in the thread.
    public var isNewestBotReply: Bool {
        guard message.role == .bot, message.kind == .text else { return false }
        return visibleTranscript.last(where: { ($0.role == .bot && $0.kind == .text) || Self.isTurnStarter($0) })?.id == message.id
    }

    /// Regenerate asks the bot to answer again.   It reruns the turn the
    /// exchange started from, so it belongs on the newest bot reply only:
    /// an older answer is not the one the reader is looking at.
    public var canRegenerate: Bool {
        guard canWrite, bot != nil, isActiveThread, !isBusy else { return false }
        guard isNewestBotReply, failedTurnRow == nil else { return false }
        return canRerun
    }

    /// A failed turn is an error row at the end of the thread.   The retry
    /// belongs on that row, because that is the turn that failed.
    public var failedTurnRow: Message? {
        guard let last = visibleTranscript.last, last.role == .bot,
              last.kind == .activity,
              last.tool?.name.hasPrefix("error:") == true else { return nil }
        return last
    }

    /// Retry offers to run a failed turn again.  It is the same rerun
    /// Regenerate is: the harness forks the turn starter and runs it again.
    public var canRetry: Bool {
        guard canWrite, bot != nil, isActiveThread, !isBusy else { return false }
        guard failedTurnRow?.id.utf8.elementsEqual(message.id.utf8) == true,
              let nearest = visibleTranscript.last(where: { Self.isTurnStarter($0) || ($0.role == .bot && $0.kind == .text) }),
              Self.isTurnStarter(nearest) else { return false }
        return canRerun
    }

    public var reusablePrompt: String? {
        guard canReuseLocalPrompt, message.role == .user, message.kind == .text,
              message.queued != true, message.queueId != message.id, message.steered != true,
              message.command == nil, message.recording == nil, message.automationSource == nil, message.comm == nil,
              message.card == nil, message.tool == nil, message.audio == nil,
              let text = message.text, !text.utf8.contains(0),
              WebhookMessageView.parse(text) == nil, ImessageMessageView.parse(text) == nil else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/"), !text.contains("<attached-"),
              !text.contains("<file-comments>") else { return nil }
        return text
    }

    /// Switching versions moves the bot's active branch, so it needs the
    /// bot's own conversation and an idle bot.
    public var canSwitchVersion: Bool {
        guard canWrite, bot != nil, isActiveThread, !isBusy else { return false }
        return versions.count > 1
    }

    /// There is an earlier version of this turn to show.
    public var canSwitchToPreviousVersion: Bool {
        canSwitchVersion && previousVersionTarget != nil
    }

    /// There is a later version of this turn to show.
    public var canSwitchToNextVersion: Bool {
        canSwitchVersion && nextVersionTarget != nil
    }

    // MARK: - The menu

    /// The actions this message offers, in menu order.
    public var availableActions: [MacConversationAction] {
        var actions: [MacConversationAction] = []
        if canReact {
            actions.append(contentsOf: MacReactionChoice.allCases.map { .toggleReaction(emoji: $0.emoji) })
        }
        if let target = previousVersionTarget, canSwitchToPreviousVersion {
            actions.append(.previousVersion(messageId: target.id))
        }
        if let target = nextVersionTarget, canSwitchToNextVersion {
            actions.append(.nextVersion(messageId: target.id))
        }
        if canEdit {
            actions.append(.editMessage(text: message.text ?? ""))
        }
        if canRegenerate {
            actions.append(.regenerate)
        }
        if canRetry {
            actions.append(.retryTurn)
        }
        if reusablePrompt != nil {
            actions.append(.reusePrompt)
        }
        return actions
    }
}
