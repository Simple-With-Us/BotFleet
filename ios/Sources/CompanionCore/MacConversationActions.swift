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
// The harness is the only place these writes exist:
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
        }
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
    /// The bot whose ACTIVE thread is this one.  Nil for a room, and for a
    /// thread the window is only reading.
    public var bot: Bot?
    /// False when the conversation is not backed by a harness that accepts
    /// writes: a native conversation, or a client that is not connected.
    public var canWrite: Bool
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
        versionGroups: MacVersionGroups? = nil
    ) {
        self.message = message
        self.threadId = threadId
        self.transcript = transcript
        self.bot = bot
        self.canWrite = canWrite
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
        canWrite && message.queued != true
    }

    /// Editing rewrites a message the person sent and runs the turn from
    /// there again.  The phone offers it on a person's own message and on an
    /// auto-delivered delegation instruction, and never on a webhook or an
    /// iMessage row: those were never written by the person.
    public var canEdit: Bool {
        guard canWrite, bot != nil, isActiveThread, !isBusy else { return false }
        guard message.kind == .text, message.recording == nil else { return false }
        guard message.role == .user || (message.role == .system && message.automationSource == "delegation") else {
            return false
        }
        guard WebhookMessageView.parse(message.text) == nil else { return false }
        guard ImessageMessageView.parse(message.text) == nil else { return false }
        return true
    }

    /// The turn starter a rerun forks: the newest person message or
    /// auto-delivered instruction in the thread, which is the row the web
    /// app reruns.
    public var turnStarter: Message? {
        transcript.last(where: { ($0.role == .user || $0.role == .system) && $0.kind == .text })
    }

    /// A rerun needs a turn starter with text to fork.
    public var canRerun: Bool {
        guard let starter = turnStarter, let text = starter.text else { return false }
        return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The newest bot reply in the thread.
    public var isNewestBotReply: Bool {
        guard message.role == .bot, message.kind == .text else { return false }
        return transcript.last(where: { $0.role == .bot && $0.kind == .text })?.id == message.id
    }

    /// Regenerate asks the bot to answer again.   It reruns the turn the
    /// exchange started from, so it belongs on the newest bot reply only:
    /// an older answer is not the one the reader is looking at.
    public var canRegenerate: Bool {
        guard canWrite, bot != nil, isActiveThread, !isBusy else { return false }
        guard isNewestBotReply else { return false }
        return canRerun
    }

    /// A failed turn is an error row at the end of the thread.   The retry
    /// belongs on that row, because that is the turn that failed.
    public var failedTurnRow: Message? {
        guard let last = transcript.last,
              last.kind == .activity,
              last.tool?.name.hasPrefix("error:") == true else { return nil }
        return last
    }

    /// Retry offers to run a failed turn again.  It is the same rerun
    /// Regenerate is: the harness forks the turn starter and runs it again.
    public var canRetry: Bool {
        guard canWrite, bot != nil, isActiveThread, !isBusy else { return false }
        guard failedTurnRow != nil else { return false }
        return canRerun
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
        return actions
    }
}
