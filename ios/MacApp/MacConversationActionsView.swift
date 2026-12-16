// The native Mac app's per-message conversation actions: emoji reactions,
// version switching, editing a message, regenerating a reply and retrying a
// failed turn.
//
// The rules live in `MacConversationActionContext` (CompanionCore), where the
// phone's own rules already live, and the wire calls are the same
// CompanionCore client methods the phone uses.  Nothing here forks a second
// client: a paired reaction toggles on `/api/threads/:tid/messages/:mid/reactions`,
// an edit forks and reruns the turn on `/api/bots/:bid/messages/:mid/edit`,
// and a version switch moves the branch on `/api/bots/:bid/active-branch`.
// The standalone Mac can write its own reactions without a harness.

import AppKit
import CompanionCore
import SwiftUI

/// The reaction chips under a message bubble, with their counts.
struct MacReactionChipsRow: View {
    let groups: [MacReactionGroup]
    let onToggle: (String) -> Void

    var body: some View {
        // Nothing at all when the message has no reactions: an empty row
        // would still claim a sliver of the bubble's spacing.
        if !groups.isEmpty {
            HStack(spacing: 6) {
                ForEach(groups) { group in
                    Button {
                        onToggle(group.emoji)
                    } label: {
                        Text(group.label)
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .tint(group.mine ? Color.accentColor : Color.secondary)
                    .help(group.mine ? "Remove your \(group.emoji) reaction" : "React with \(group.emoji)")
                }
            }
            .accessibilityElement(children: .contain)
        }
    }
}

/// The "2 of 3" switcher under a message bubble: the older and newer
/// versions of the same turn.
struct MacVersionSwitcher: View {
    let index: Int
    let total: Int
    let canGoBack: Bool
    let canGoForward: Bool
    let onPrevious: () -> Void
    let onNext: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button {
                onPrevious()
            } label: {
                Image(systemName: "chevron.left")
                    .accessibilityHidden(true)
            }
            .disabled(!canGoBack)
            .help("Show the previous version of this turn")
            .accessibilityLabel("Previous Version")

            Text("\(index + 1) of \(total)")

            Button {
                onNext()
            } label: {
                Image(systemName: "chevron.right")
                    .accessibilityHidden(true)
            }
            .disabled(!canGoForward)
            .help("Show the next version of this turn")
            .accessibilityLabel("Next Version")
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
    }
}

/// The conversation actions a message bubble offers, as context-menu items.
enum MacConversationActionMenu {
    /// The menu items, in the order they read.
    ///
    /// `onEdit` opens the editor rather than writing, because the write
    /// needs the new text.  Every other action is performed as it stands.
    @ViewBuilder
    static func items(
        context: MacConversationActionContext,
        onEdit: @escaping () -> Void,
        onAction: @escaping (MacConversationAction) -> Void
    ) -> some View {
        if context.canReact {
            Menu {
                ForEach(MacReactionChoice.allCases, id: \.rawValue) { choice in
                    Button {
                        onAction(.toggleReaction(emoji: choice.emoji))
                    } label: {
                        Text(choice.emoji)
                    }
                    .help("React with \(choice.emoji)")
                }
            } label: {
                Text("Add Reaction")
            }
            .help("React to this message")
        }
        if context.canEdit {
            Divider()
            Button {
                onEdit()
            } label: {
                Text("Edit Message")
            }
            .help("Edit this message and run the turn again")
        }
        if context.canRegenerate {
            Button {
                onAction(.regenerate)
            } label: {
                Text("Regenerate")
            }
            .help("Ask the bot to answer again")
        }
        if context.canRetry {
            Button {
                onAction(.retryTurn)
            } label: {
                Text("Retry Turn")
            }
            .help("Run this failed turn again")
        }
    }
}

/// The message being edited, so the sheet can be presented by identity.
struct MacMessageEditRequest: Identifiable {
    /// The message's id: one bubble edits at a time.
    let id: String
    /// The text the message carries now, which the sheet opens with.
    let text: String
}

/// The sheet that edits a message the person sent.
///
/// Editing forks the turn from the new text and runs it again, so the old
/// answer stays reachable through the version switcher.
struct MacMessageEditSheet: View {
    let onSave: (String) -> Void
    let onCancel: () -> Void

    @State private var text: String

    init(originalText: String, onSave: @escaping (String) -> Void, onCancel: @escaping () -> Void) {
        self.onSave = onSave
        self.onCancel = onCancel
        _text = State(initialValue: originalText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Message")
                .font(.headline)
            TextEditor(text: $text)
                .font(.body)
                .frame(minWidth: 460, minHeight: 160)
            Text("This creates a new version and continues from there.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Spacer()
                Button("Cancel", role: .cancel, action: onCancel)
                Button("Save") {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    onSave(trimmed)
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
    }
}

extension MacSession {
    /// The bot whose ACTIVE thread is this one.
    ///
    /// Editing, branching and rerunning are bot-level harness routes, so
    /// they apply to the bot's own conversation and never to another one
    /// the window is only reading.
    func conversationBot(forThread threadId: String) -> Bot? {
        state.bots.first { $0.threadId == threadId }
    }

    /// What one message offers, read from the state the window already has.
    func conversationContext(
        for message: Message,
        threadId: String,
        versionGroups: MacVersionGroups? = nil
    ) -> MacConversationActionContext {
        MacConversationActionContext(
            message: message,
            threadId: threadId,
            transcript: state.transcript(forThread: threadId),
            bot: conversationBot(forThread: threadId),
            canWrite: harnessClient != nil,
            supportsBranches: state.conversationBranchesSupported,
            versionGroups: versionGroups,
            canWriteLocalReactions: nativeReactionChat != nil
                && composerTarget?.threadId.utf8.elementsEqual(threadId.utf8) == true
        )
    }

    /// Runs one conversation action against the harness.
    ///
    /// The calls are the ones the phone makes: the reaction answers with
    /// the patched message, the branch switch answers with the new leaf,
    /// and an edit forks the turn and runs it again.
    func performConversationAction(
        _ action: MacConversationAction,
        context: MacConversationActionContext,
        target: ComposerTarget?
    ) async {
        guard let target, isCurrentConversationAction(target, context: context) else { return }
        if case .toggleReaction(let emoji) = action, let native = nativeReactionChat {
            await setNativeConversationReaction(emoji, context: context, target: target, chat: native)
            return
        }
        guard let client = harnessClient else { return }
        do {
            switch action {
            case .toggleReaction(let emoji):
                guard context.canReact else { return }
                let patched = try await client.toggleReaction(
                    threadId: context.threadId,
                    messageId: context.message.id,
                    emoji: emoji
                )
                guard isCurrentConversationAction(target, context: context),
                      patched.id.utf8.elementsEqual(context.message.id.utf8) else { return }
                state.apply(.messagePatch(threadId: context.threadId, message: patched))
            case .previousVersion(let messageId), .nextVersion(let messageId):
                guard let bot = context.bot else { return }
                let leaf = try await client.setActiveBranch(
                    botId: bot.id,
                    messageId: messageId
                )
                guard isCurrentConversationAction(target, context: context) else { return }
                state.apply(.thread(threadId: bot.threadId, activeLeafId: leaf))
            case .editMessage(let text):
                guard let bot = context.bot else { return }
                try await client.edit(
                    botId: bot.id,
                    messageId: context.message.id,
                    text: text
                )
            case .regenerate, .retryTurn:
                // Both rerun the turn that started the exchange: the harness
                // forks the turn starter and runs it again, and the old
                // answer stays reachable through the version switcher.
                guard let bot = context.bot,
                      let starter = context.turnStarter,
                      let text = starter.text else { return }
                try await client.edit(
                    botId: bot.id,
                    messageId: starter.id,
                    text: text
                )
            }
            guard isCurrentConversationAction(target, context: context) else { return }
            conversationActionErrorMessage = nil
        } catch {
            guard isCurrentConversationAction(target, context: context) else { return }
            conversationActionErrorMessage =
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    private func isCurrentConversationAction(_ target: ComposerTarget, context: MacConversationActionContext) -> Bool {
        guard !Task.isCancelled, status.isConnected, let current = composerTarget,
              current.generation == target.generation,
              current.threadId.utf8.elementsEqual(target.threadId.utf8),
              context.threadId.utf8.elementsEqual(target.threadId.utf8) else { return false }
        switch (current.destination, target.destination) {
        case let (.bot(currentID), .bot(expectedID)), let (.room(currentID), .room(expectedID)):
            return currentID.utf8.elementsEqual(expectedID.utf8)
        default:
            return false
        }
    }

    private func setNativeConversationReaction(
        _ emoji: String, context: MacConversationActionContext, target: ComposerTarget, chat: NativeDesktopChat
    ) async {
        let owner: NativeDesktopReactionRequest.Owner
        switch target.destination {
        case .bot(let id): owner = .bot(id)
        case .room(let id): owner = .room(id)
        }
        guard context.canWriteLocalReactions,
              let request = NativeDesktopReactionRequest(
                  owner: owner, threadId: target.threadId, message: context.message, emoji: emoji
              ), state.messages[target.threadId]?.contains(where: request.matches) == true else { return }
        do {
            let receipt = try await chat.setReaction(request)
            guard isCurrentConversationAction(target, context: context), nativeReactionChat != nil,
                  let current = state.messages[target.threadId]?.first(where: request.matches),
                  let patch = request.applyingReceipt(receipt, to: current) else { return }
            state.apply(.messagePatch(threadId: target.threadId, message: patch))
            conversationActionErrorMessage = nil
        } catch {
            guard isCurrentConversationAction(target, context: context) else { return }
            conversationActionErrorMessage = error.localizedDescription
        }
    }
}
