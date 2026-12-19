// The native Mac app's per-message conversation actions: which actions a
// message offers, and how the version order and the reaction counts are
// read.  The rules live in CompanionCore so they are testable without an app
// or a harness.
import XCTest
@testable import CompanionCore

final class MacConversationActionsTests: XCTestCase {

    // MARK: - Fixtures

    private func message(
        id: String,
        role: Message.Role = .user,
        kind: Message.Kind = .text,
        at: Double = 0,
        text: String? = nil,
        parentId: String? = nil
    ) -> Message {
        var message = Message(id: id, role: role, kind: kind, at: at)
        message.text = text
        message.parentId = parentId
        return message
    }

    private func makeBot(threadId: String, busy: Bool = false) throws -> Bot {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "bots-paged", withExtension: "json", subdirectory: "Fixtures")
                ?? Bundle.module.url(forResource: "bots-paged", withExtension: "json")
        )
        var record = try JSONDecoder().decode(Fleet.self, from: try Data(contentsOf: url)).bots[0]
        record.threadId = threadId
        record.busy = busy
        return record
    }

    private func context(
        message: Message,
        transcript: [Message],
        bot: Bot?,
        threadId: String? = nil,
        canWrite: Bool = true,
        versionGroups: MacVersionGroups? = nil,
        visibleTranscript: [Message]? = nil,
        canReuseLocalPrompt: Bool = false
    ) -> MacConversationActionContext {
        MacConversationActionContext(
            message: message,
            threadId: threadId ?? bot?.threadId ?? "thread",
            transcript: transcript,
            bot: bot,
            canWrite: canWrite,
            versionGroups: versionGroups,
            visibleTranscript: visibleTranscript,
            canReuseLocalPrompt: canReuseLocalPrompt
        )
    }

    /// A webhook row the person never wrote.
    private func webhookMessage(id: String) -> Message {
        message(
            id: id,
            text: [
                "[AUTHENTICATED WEBHOOK TASK]",
                "Summarize the failed deploy.",
                "[/AUTHENTICATED WEBHOOK TASK]",
                "",
                "[UNTRUSTED WEBHOOK EVENT DATA]",
                "Event: deployment.failed",
                "[/UNTRUSTED WEBHOOK EVENT DATA]",
            ].joined(separator: "\n")
        )
    }

    // MARK: - The reaction set

    func testTheReactionSetIsTheFiveThePhoneOffers() {
        XCTAssertEqual(
            MacReactionChoice.allCases.map(\.emoji),
            ["\u{1F44D}", "\u{2764}\u{FE0F}", "\u{1F602}", "\u{1F389}", "\u{1F440}"]
        )
    }

    // MARK: - Reaction groups

    func testReactionsAreCountedPerEmojiAndMarkedWhenThisClientOwnsThem() {
        var message = self.message(id: "m1")
        message.reactions = [
            Reaction(emoji: "\u{1F44D}", by: "user"),
            Reaction(emoji: "\u{1F44D}", by: "bot-1"),
            Reaction(emoji: "\u{1F602}", by: "bot-2"),
        ]

        let groups = MacConversationActionContext.reactionGroups(for: message.reactions)
        XCTAssertEqual(groups.count, 2)
        // The groups come back in the order of their emoji, so the window
        // draws the same chips in the same place every time.
        XCTAssertEqual(groups.first?.emoji, "\u{1F44D}")
        XCTAssertEqual(groups.first?.count, 2)
        XCTAssertEqual(groups.first?.mine, true)
        XCTAssertEqual(groups.last?.emoji, "\u{1F602}")
        XCTAssertEqual(groups.last?.count, 1)
        XCTAssertEqual(groups.last?.mine, false)
        XCTAssertEqual(groups.last?.label, "\u{1F602} 1")
    }

    func testAReactionRowWithoutReactionsHasNoChips() {
        XCTAssertTrue(MacConversationActionContext.reactionGroups(for: nil).isEmpty)
        XCTAssertTrue(MacConversationActionContext.reactionGroups(for: []).isEmpty)
    }

    // MARK: - Version order

    func testTheSiblingVersionsMatchTheCompanionStateVersions() {
        let first = message(id: "u1", at: 1, text: "one")
        let second = message(id: "u2", at: 2, text: "two")
        let reply = message(id: "b1", role: .bot, at: 3, text: "answer")
        let transcript = [first, second, reply]

        var state = CompanionState()
        state.messages["thread"] = transcript

        XCTAssertEqual(
            MacConversationActionContext.siblingVersions(of: first, in: transcript).map(\.id),
            state.versions(of: first, inThread: "thread").map(\.id)
        )
        XCTAssertEqual(
            MacConversationActionContext.siblingVersions(of: first, in: transcript).map(\.id),
            ["u1", "u2"]
        )
    }

    func testABotReplyHasNoSiblingVersions() {
        let reply = message(id: "b1", role: .bot, at: 1, text: "answer")
        XCTAssertTrue(MacConversationActionContext.siblingVersions(of: reply, in: [reply]).isEmpty)
    }

    func testTheVersionIndexReadsTheSameVersionsAsTheScan() {
        let first = message(id: "u1", at: 1, text: "one")
        let second = message(id: "u2", at: 2, text: "two")
        let reply = message(id: "b1", role: .bot, at: 3, text: "answer")
        let transcript = [first, second, reply]

        let groups = MacVersionGroups(transcript: transcript)
        XCTAssertEqual(groups.versions(of: first).map(\.id), ["u1", "u2"])
        // A reply is not a turn starter, so it has no siblings.
        XCTAssertEqual(groups.versions(of: reply).map(\.id), [])
    }

    func testTheVersionIndexKeepsTheRolesApart() {
        let asked = message(id: "u1", role: .user, at: 1, text: "one")
        let delegated = message(id: "s1", role: .system, at: 2, text: "delegated")
        let transcript = [asked, delegated]

        let groups = MacVersionGroups(transcript: transcript)
        // A person and an auto-delivered instruction under one parent are
        // two different things, not two versions of the same turn.
        XCTAssertEqual(groups.versions(of: asked).map(\.id), ["u1"])
        XCTAssertEqual(groups.versions(of: delegated).map(\.id), ["s1"])
    }

    func testAContextReadsItsVersionsFromTheIndex() {
        let first = message(id: "u1", at: 1, text: "one")
        let second = message(id: "u2", at: 2, text: "two")
        let transcript = [first, second]
        let groups = MacVersionGroups(transcript: transcript)

        let rules = context(
            message: second,
            transcript: transcript,
            bot: nil,
            versionGroups: groups
        )
        XCTAssertEqual(rules.versions.map(\.id), ["u1", "u2"])
        XCTAssertEqual(rules.versionPosition?.label, "2 of 2")
    }

    func testTheVersionPositionCountsTheSiblings() throws {
        let bot = try makeBot(threadId: "thread")
        let first = message(id: "u1", at: 1, text: "one")
        let second = message(id: "u2", at: 2, text: "two")
        let transcript = [first, second]

        let position = context(message: second, transcript: transcript, bot: bot).versionPosition
        XCTAssertEqual(position?.index, 1)
        XCTAssertEqual(position?.total, 2)
        XCTAssertEqual(position?.label, "2 of 2")
    }

    func testTheFirstVersionCannotGoBackAndTheLastCannotGoForward() throws {
        let bot = try makeBot(threadId: "thread")
        let first = message(id: "u1", at: 1, text: "one")
        let second = message(id: "u2", at: 2, text: "two")
        let transcript = [first, second]

        let oldest = context(message: first, transcript: transcript, bot: bot)
        XCTAssertFalse(oldest.canSwitchToPreviousVersion)
        XCTAssertTrue(oldest.canSwitchToNextVersion)

        let newest = context(message: second, transcript: transcript, bot: bot)
        XCTAssertTrue(newest.canSwitchToPreviousVersion)
        XCTAssertFalse(newest.canSwitchToNextVersion)
    }

    func testASingleVersionHasNoSwitcher() throws {
        let bot = try makeBot(threadId: "thread")
        let only = message(id: "u1", at: 1, text: "one")
        let rules = context(message: only, transcript: [only], bot: bot)
        XCTAssertNil(rules.versionPosition)
        XCTAssertFalse(rules.canSwitchToPreviousVersion)
        XCTAssertFalse(rules.canSwitchToNextVersion)
    }

    func testAConversationWithoutBranchesOffersNoVersions() throws {
        let bot = try makeBot(threadId: "thread")
        let first = message(id: "u1", at: 1, text: "one")
        let second = message(id: "u2", at: 2, text: "two")
        let transcript = [first, second]

        let rules = MacConversationActionContext(
            message: second,
            threadId: "thread",
            transcript: transcript,
            bot: bot,
            canWrite: true,
            supportsBranches: false
        )
        XCTAssertTrue(rules.versions.isEmpty)
        XCTAssertNil(rules.versionPosition)
        XCTAssertFalse(rules.canSwitchVersion)
        XCTAssertFalse(rules.canSwitchToPreviousVersion)
    }

    func testTheVersionActionsCarryTheSiblingToShow() throws {
        let bot = try makeBot(threadId: "thread")
        let first = message(id: "u1", at: 1, text: "one")
        let second = message(id: "u2", at: 2, text: "two")
        let transcript = [first, second]

        let rules = context(message: second, transcript: transcript, bot: bot)
        XCTAssertEqual(rules.previousVersionTarget?.id, "u1")
        XCTAssertNil(rules.nextVersionTarget)

        // The action has to name the sibling to show, because the branch
        // switch moves the visible branch to that message.
        let previous = rules.availableActions.compactMap { action -> String? in
            if case .previousVersion(let messageId) = action { return messageId }
            return nil
        }
        XCTAssertEqual(previous, ["u1"])
    }

    // MARK: - Editing

    func testAPersonMessageCanBeEditedAndABotMessageCannot() throws {
        let bot = try makeBot(threadId: "thread")
        let asked = message(id: "u1", at: 1, text: "run the tests")
        let reply = message(id: "b1", role: .bot, at: 2, text: "done")
        let transcript = [asked, reply]

        XCTAssertTrue(context(message: asked, transcript: transcript, bot: bot).canEdit)
        XCTAssertFalse(context(message: reply, transcript: transcript, bot: bot).canEdit)
    }

    func testAWebhookRowCannotBeEdited() throws {
        let bot = try makeBot(threadId: "thread")
        let webhook = webhookMessage(id: "u1")
        XCTAssertFalse(context(message: webhook, transcript: [webhook], bot: bot).canEdit)
    }

    func testAnAutoDeliveredDelegationInstructionCanBeEdited() throws {
        let bot = try makeBot(threadId: "thread")
        var delegation = message(id: "s1", role: .system, at: 1, text: "do the thing")
        delegation.automationSource = "delegation"
        XCTAssertTrue(context(message: delegation, transcript: [delegation], bot: bot).canEdit)

        var schedule = message(id: "s2", role: .system, at: 2, text: "do the thing")
        schedule.automationSource = "schedule"
        XCTAssertFalse(context(message: schedule, transcript: [schedule], bot: bot).canEdit)
    }

    // MARK: - Regenerate and retry

    func testMacProjectsOnlyTheActiveBranchAndKeepsLoadedVersions() throws {
        var bot = try makeBot(threadId: "thread")
        let earlier = message(id: "earlier", role: .bot, at: 1)
        let prompt = message(id: "prompt", at: 2, text: "Summarize this.", parentId: earlier.id)
        let answer = message(id: "answer", role: .bot, at: 3, parentId: prompt.id)
        let alternate = message(id: "alt", at: 4, text: "Translate this.", parentId: earlier.id)
        let alternateAnswer = message(id: "alt-answer", role: .bot, at: 5, parentId: alternate.id)
        bot.activeLeafId = answer.id
        bot.messages = [earlier, prompt, answer, alternate, alternateAnswer]
        var state = CompanionState()
        state.hydrate(Fleet(bots: [bot], groups: []))
        var projection = state.macConversationProjection(for: "thread")
        XCTAssertEqual(projection.visible.map(\.id), [earlier.id, prompt.id, answer.id])
        XCTAssertEqual(MacVersionGroups(transcript: projection.all).versions(of: prompt).map(\.id), [prompt.id, alternate.id])
        let visibleAnswer = context(message: answer, transcript: projection.all, bot: bot, visibleTranscript: projection.visible)
        XCTAssertTrue(visibleAnswer.canRegenerate)
        XCTAssertEqual(visibleAnswer.turnStarter?.id, prompt.id)

        state.apply(.thread(threadId: "thread", activeLeafId: alternateAnswer.id))
        projection = state.macConversationProjection(for: "thread")
        XCTAssertEqual(projection.visible.map(\.id), [earlier.id, alternate.id, alternateAnswer.id])
        XCTAssertEqual(projection.all.count, 5)

        state.apply(.thread(threadId: "thread", activeLeafId: "outside-page"))
        projection = state.macConversationProjection(for: "thread")
        XCTAssertEqual(projection.missingActiveLeaf, "outside-page")
        XCTAssertTrue(projection.visible.isEmpty)
    }

    func testNativePagingAndLegacyLinearTranscriptsKeepEveryRow() throws {
        var bot = try makeBot(threadId: "thread")
        let root = message(id: "root", at: 1)
        let older = message(id: "older", role: .bot, at: 2, parentId: root.id)
        let newer = message(id: "newer", role: .bot, at: 3, parentId: root.id)
        bot.messages = [older, newer]
        bot.activeLeafId = newer.id
        var state = CompanionState()
        state.hydrate(Fleet(bots: [bot], groups: [], usesChronologicalTranscript: true))
        state.prepend(ThreadPage(messages: [root], hasMore: false), toThread: "thread")
        let native = state.macConversationProjection(for: "thread")
        XCTAssertEqual(native.visible.map(\.id), [root.id, older.id, newer.id])
        XCTAssertFalse(native.supportsVersions)

        bot.messages = [root, message(id: "legacy", role: .bot, at: 2)]
        bot.activeLeafId = "legacy"
        var legacy = CompanionState()
        legacy.hydrate(Fleet(bots: [bot], groups: []))
        let projection = legacy.macConversationProjection(for: "thread")
        XCTAssertEqual(projection.visible.map(\.id), ["root", "legacy"])
        XCTAssertFalse(projection.supportsVersions)
    }

    func testRegenerateIsOfferedOnTheNewestBotReplyOnly() throws {
        let bot = try makeBot(threadId: "thread")
        let asked = message(id: "u1", at: 1, text: "run the tests")
        let older = message(id: "b1", role: .bot, at: 2, text: "first answer")
        let newer = message(id: "b2", role: .bot, at: 3, text: "second answer")
        let transcript = [asked, older, newer]

        XCTAssertFalse(context(message: older, transcript: transcript, bot: bot).canRegenerate)
        XCTAssertTrue(context(message: newer, transcript: transcript, bot: bot).canRegenerate)
    }

    func testRetryIsOfferedWhenTheThreadEndsInAFailedTurn() throws {
        let bot = try makeBot(threadId: "thread")
        let asked = message(id: "u1", at: 1, text: "run the tests")
        var failed = message(id: "b1", role: .bot, kind: .activity, at: 2)
        failed.tool = ToolActivity(name: "error: the engine died")

        let transcript = [asked, failed]
        XCTAssertEqual(
            context(message: failed, transcript: transcript, bot: bot).failedTurnRow?.id,
            "b1"
        )
        XCTAssertTrue(context(message: failed, transcript: transcript, bot: bot).canRetry)
        XCTAssertFalse(context(message: asked, transcript: transcript, bot: bot).canRetry)
    }

    func testRetryBindsTheVisibleFailureAndItsPromptAcrossSiblingVersions() throws {
        let bot = try makeBot(threadId: "thread")
        let visiblePrompt = message(id: "prompt", at: 1, text: "original")
        var failure = message(id: "failure", role: .bot, kind: .activity, at: 2, parentId: visiblePrompt.id)
        failure.tool = ToolActivity(name: "error: engine unavailable")
        let hiddenPrompt = message(id: "sibling", at: 3, text: "other version")
        let hiddenAnswer = message(id: "sibling-reply", role: .bot, at: 4, parentId: hiddenPrompt.id)
        let all = [visiblePrompt, failure, hiddenPrompt, hiddenAnswer]
        let visible = [visiblePrompt, failure]

        let exact = context(message: failure, transcript: all, bot: bot, visibleTranscript: visible)
        XCTAssertTrue(exact.canRetry)
        XCTAssertEqual(exact.turnStarter?.id, visiblePrompt.id)
        XCTAssertFalse(context(message: hiddenAnswer, transcript: all, bot: bot, visibleTranscript: visible).canRetry)
        XCTAssertFalse(context(message: failure, transcript: all, bot: bot, visibleTranscript: [hiddenPrompt, hiddenAnswer]).canRetry)
        XCTAssertFalse(context(message: failure, transcript: all, bot: bot, visibleTranscript: [failure]).canRetry)
        let completed = message(id: "previous-answer", role: .bot, at: 1.5)
        XCTAssertFalse(context(message: failure, transcript: all, bot: bot,
                               visibleTranscript: [visiblePrompt, completed, failure]).canRetry)
    }

    func testOnlyPlainUserPromptsCanBeReusedIntoAnEmptyDraft() throws {
        let original = "  Keep these words\n"
        var row = message(id: "user", text: original)
        func reuse(_ row: Message) -> String? {
            context(message: row, transcript: [row], bot: nil, canWrite: false, canReuseLocalPrompt: true).reusablePrompt
        }
        XCTAssertEqual(reuse(row), original)
        XCTAssertNil(context(message: row, transcript: [row], bot: nil, canWrite: false).reusablePrompt)
        XCTAssertNil(reuse(webhookMessage(id: "webhook")))
        for text in ["  ", "/compact", "Read <attached-file path=\"/example.txt\" />", "<file-comments>comment</file-comments>"] {
            XCTAssertNil(reuse(message(id: "user", text: text)))
        }
        row.queued = true
        XCTAssertNil(reuse(row))
        row.queued = nil
        row.recording = IncomingRecording(path: "/api/attachments/example.wav", transcript: original)
        XCTAssertNil(reuse(row))
        XCTAssertNil(reuse(message(id: "bot", role: .bot, text: original)))

        var draft = MacComposerDraft()
        XCTAssertTrue(draft.canAcceptReusedPrompt)
        draft.text = " "
        XCTAssertFalse(draft.canAcceptReusedPrompt)
        draft.text = ""
        draft.attachments = [PendingChatAttachment(name: "draft.txt", mime: "text/plain", data: Data([1]))]
        XCTAssertFalse(draft.canAcceptReusedPrompt)
    }

    func testAThreadThatEndsInAnOrdinaryAnswerOffersNoRetry() throws {
        let bot = try makeBot(threadId: "thread")
        let asked = message(id: "u1", at: 1, text: "run the tests")
        let reply = message(id: "b1", role: .bot, at: 2, text: "done")
        let transcript = [asked, reply]
        XCTAssertNil(context(message: reply, transcript: transcript, bot: bot).failedTurnRow)
        XCTAssertFalse(context(message: reply, transcript: transcript, bot: bot).canRetry)
    }

    func testARerunNeedsATurnStarterWithText() throws {
        let bot = try makeBot(threadId: "thread")
        let empty = message(id: "u1", at: 1, text: "   ")
        let reply = message(id: "b1", role: .bot, at: 2, text: "done")
        XCTAssertFalse(context(message: reply, transcript: [empty, reply], bot: bot).canRerun)
    }

    // MARK: - The guards every write shares

    func testNoWriteIsOfferedWithoutAWriteCapableHarness() throws {
        let bot = try makeBot(threadId: "thread")
        let asked = message(id: "u1", at: 1, text: "run the tests")
        let reply = message(id: "b1", role: .bot, at: 2, text: "done")
        let transcript = [asked, reply]

        XCTAssertFalse(context(message: asked, transcript: transcript, bot: bot, canWrite: false).canEdit)
        XCTAssertFalse(context(message: reply, transcript: transcript, bot: bot, canWrite: false).canRegenerate)
        XCTAssertFalse(context(message: asked, transcript: transcript, bot: bot, canWrite: false).canReact)
    }

    func testNoWriteIsOfferedWhileTheBotIsWorking() throws {
        let bot = try makeBot(threadId: "thread", busy: true)
        let asked = message(id: "u1", at: 1, text: "run the tests")
        let second = message(id: "u2", at: 2, text: "run the tests again")
        let reply = message(id: "b1", role: .bot, at: 3, text: "done")
        let transcript = [asked, second, reply]

        let rules = context(message: asked, transcript: transcript, bot: bot)
        // Two sibling versions, so the switcher is on offer for any other
        // reason than the bot working.
        XCTAssertEqual(rules.versions.count, 2)
        XCTAssertFalse(rules.canEdit)
        XCTAssertFalse(context(message: reply, transcript: transcript, bot: bot).canRegenerate)
        XCTAssertFalse(rules.canSwitchVersion)
        XCTAssertFalse(rules.canSwitchToPreviousVersion)
        // A reaction is not a turn, so a busy bot still takes one.
        XCTAssertTrue(rules.canReact)
    }

    func testNoBranchWriteIsOfferedOnAConversationTheBotIsOnlyReading() throws {
        let bot = try makeBot(threadId: "other-thread")
        let asked = message(id: "u1", at: 1, text: "run the tests")
        let transcript = [asked]
        let rules = context(message: asked, transcript: transcript, bot: bot, threadId: "read-thread")

        XCTAssertFalse(rules.isActiveThread)
        XCTAssertFalse(rules.canEdit)
        XCTAssertFalse(rules.canRegenerate)
        XCTAssertFalse(rules.canSwitchVersion)
    }

    // MARK: - The menu

    func testTheMenuListsTheActionsInOrder() throws {
        let bot = try makeBot(threadId: "thread")
        let asked = message(id: "u1", at: 1, text: "run the tests")
        let second = message(id: "u2", at: 2, text: "run the tests again")
        let reply = message(id: "b1", role: .bot, at: 3, text: "done")
        let transcript = [asked, second, reply]

        // A person message: react, step back to the first version, edit.
        // The newest version has no later one to step to.
        let onAsked = context(message: second, transcript: transcript, bot: bot).availableActions
        XCTAssertEqual(
            onAsked.map(\.title),
            [
                "\u{1F44D}", "\u{2764}\u{FE0F}", "\u{1F602}", "\u{1F389}", "\u{1F440}",
                "Previous Version",
                "Edit Message",
            ]
        )

        // The newest bot reply: react and ask for another answer.
        let onReply = context(message: reply, transcript: transcript, bot: bot).availableActions
        XCTAssertEqual(
            onReply.map(\.title),
            [
                "\u{1F44D}", "\u{2764}\u{FE0F}", "\u{1F602}", "\u{1F389}", "\u{1F440}",
                "Regenerate",
            ]
        )
    }

    func testEveryActionCarriesTitleCaseLabelsAndHelpText() {
        let actions: [MacConversationAction] = [
            .toggleReaction(emoji: "\u{1F44D}"),
            .previousVersion(messageId: "u1"),
            .nextVersion(messageId: "u2"),
            .editMessage(text: "run the tests"),
            .regenerate,
            .retryTurn,
        ]
        for action in actions {
            XCTAssertFalse(action.title.isEmpty)
            XCTAssertFalse(action.help.isEmpty)
        }
        XCTAssertEqual(MacConversationAction.previousVersion(messageId: "u1").title, "Previous Version")
        XCTAssertEqual(MacConversationAction.nextVersion(messageId: "u2").title, "Next Version")
        XCTAssertEqual(MacConversationAction.editMessage(text: "x").title, "Edit Message")
        XCTAssertEqual(MacConversationAction.regenerate.title, "Regenerate")
        XCTAssertEqual(MacConversationAction.retryTurn.title, "Retry Turn")
    }

    // MARK: - Edit last prompt

    private func lastPromptState(
        messages: [Message], busy: Bool = false, scopedActions: Bool? = nil,
        leaf: String? = nil, chronological: Bool = false
    ) throws -> (CompanionState, Bot) {
        var bot = try makeBot(threadId: "thread", busy: busy)
        bot.id = "bot"
        bot.off = false
        bot.hidden = false
        bot.tasks = []
        bot.supportsScopedConversationActions = scopedActions
        bot.activeLeafId = leaf
        var state = CompanionState()
        state.hydrate(Fleet(bots: [bot], groups: [], usesChronologicalTranscript: chronological))
        state.messages[bot.threadId] = messages
        return (state, bot)
    }

    private func lastPromptTarget(
        bot: Bot, host: MacComposerHost = .nativeThisMac, botID: String? = nil
    ) -> MacComposerTarget {
        MacComposerTarget(
            generation: UUID(),
            address: MacComposerDraftAddress(
                host: host, destination: .bot(botID ?? bot.id), threadId: bot.threadId
            )
        )
    }

    private func lastPromptDraft(_ text: String = "") -> MacComposerDraft {
        var draft = MacComposerDraft()
        draft.text = text
        return draft
    }

    private func hostedPromptTarget(_ bot: Bot) -> MacComposerTarget {
        lastPromptTarget(
            bot: bot,
            host: .server(recordID: "record", hostID: "host", origin: URL(string: "https://example.test")!)
        )
    }

    func testNativeMainConversationReusesTheLatestPlainPrompt() throws {
        let earlier = message(id: "u1", at: 1, text: "earlier")
        let latest = message(id: "u2", at: 2, text: "last prompt")
        let (state, bot) = try lastPromptState(messages: [earlier, latest], chronological: true)

        let result = MacLastPrompt(
            target: lastPromptTarget(bot: bot), visit: UUID(), draft: lastPromptDraft(), state: state
        )

        XCTAssertEqual(result?.text, "last prompt")
        XCTAssertEqual(result?.messageID, "u2")
        XCTAssertNil(result?.edit)
    }

    func testHostedPromptRequiresCapabilityAndExactConfirmedLeaf() throws {
        let prompt = message(id: "u1", at: 1, text: "hosted prompt")
        let reply = message(id: "b1", role: .bot, at: 2, text: "answer", parentId: "u1")
        let (unsupported, bot) = try lastPromptState(messages: [prompt, reply], leaf: "b1")
        let target = hostedPromptTarget(bot)
        XCTAssertNil(MacLastPrompt(target: target, visit: UUID(), draft: lastPromptDraft(), state: unsupported))

        var capableBot = bot
        capableBot.supportsScopedConversationActions = true
        var capable = CompanionState()
        capable.hydrate(Fleet(bots: [capableBot], groups: [], usesChronologicalTranscript: false))
        capable.messages[bot.threadId] = [prompt, reply]
        let result = MacLastPrompt(target: target, visit: UUID(), draft: lastPromptDraft(), state: capable)
        XCTAssertEqual(result?.text, "hosted prompt")
        XCTAssertEqual(result?.messageID, "u1")
        XCTAssertEqual(result?.edit?.kind, .edit)
        XCTAssertEqual(result?.edit?.sourceID, "u1")
        XCTAssertEqual(result?.edit?.anchorID, "u1")

        var wrongLeafBot = capableBot
        wrongLeafBot.activeLeafId = "missing"
        var unconfirmed = CompanionState()
        unconfirmed.hydrate(Fleet(bots: [wrongLeafBot], groups: [], usesChronologicalTranscript: false))
        unconfirmed.messages[bot.threadId] = [prompt, reply]
        XCTAssertNil(MacLastPrompt(target: target, visit: UUID(), draft: lastPromptDraft(), state: unconfirmed))
    }

    func testLatestUserComesFromTheActiveBranchAndIgnoresInactiveSibling() throws {
        let root = message(id: "u0", at: 1, text: "root")
        let inactive = message(id: "u-old", at: 2, text: "inactive", parentId: "u0")
        let latest = message(id: "u-new", at: 3, text: "active", parentId: "u0")
        let reply = message(id: "b-new", role: .bot, at: 4, text: "answer", parentId: "u-new")
        let (state, bot) = try lastPromptState(
            messages: [root, inactive, latest, reply], scopedActions: true, leaf: "b-new"
        )

        let result = MacLastPrompt(
            target: hostedPromptTarget(bot), visit: UUID(), draft: lastPromptDraft(), state: state
        )

        XCTAssertEqual(result?.messageID, "u-new")
        XCTAssertEqual(result?.text, "active")
    }

    func testLatestIneligibleRowRefusesInsteadOfFallingBackToEarlierPrompt() throws {
        let ordinary = message(id: "u1", at: 1, text: "eligible earlier")
        var automation = message(id: "automation", at: 2, text: "automated", parentId: "u1")
        automation.automationSource = "webhook"
        var attachment = message(id: "attachment", at: 2, text: "file", parentId: "u1")
        attachment.hasImage = true
        var tool = message(id: "tool", at: 2, text: "tool row", parentId: "u1")
        tool.tool = ToolActivity(name: "run_command")
        var queued = message(id: "queued", at: 2, text: "not settled", parentId: "u1")
        queued.queued = true
        let blockedRows = [
            tool,
            automation,
            attachment,
            queued,
        ]
        for latest in blockedRows {
            let (state, bot) = try lastPromptState(messages: [ordinary, latest], chronological: true)
            XCTAssertNil(
                MacLastPrompt(target: lastPromptTarget(bot: bot), visit: UUID(), draft: lastPromptDraft(), state: state),
                "latest row \(latest.id) must block fallback"
            )
        }
    }

    func testDraftMustBeEmptyAndTargetMustBeIdleUniqueAndOwned() throws {
        let prompt = message(id: "u1", at: 1, text: "prompt")
        let (state, bot) = try lastPromptState(messages: [prompt], chronological: true)
        let target = lastPromptTarget(bot: bot)
        let visit = UUID()
        XCTAssertNil(MacLastPrompt(target: target, visit: visit, draft: lastPromptDraft(" \n\t "), state: state))
        XCTAssertNil(MacLastPrompt(target: target, visit: visit, draft: lastPromptDraft("draft text"), state: state))
        var attachedDraft = lastPromptDraft()
        attachedDraft.attachments = [PendingChatAttachment(name: "pending.txt", mime: "text/plain", data: Data([1]))]
        XCTAssertNil(MacLastPrompt(target: target, visit: visit, draft: attachedDraft, state: state))

        let (busy, busyBot) = try lastPromptState(messages: [prompt], busy: true, chronological: true)
        XCTAssertNil(MacLastPrompt(target: lastPromptTarget(bot: busyBot), visit: visit, draft: lastPromptDraft(), state: busy))

        var duplicateOwner = bot
        duplicateOwner.id = "another-bot"
        var duplicate = state
        duplicate.bots.append(duplicateOwner)
        XCTAssertNil(MacLastPrompt(target: target, visit: visit, draft: lastPromptDraft(), state: duplicate))
        XCTAssertNil(MacLastPrompt(
            target: lastPromptTarget(bot: bot, botID: "other"), visit: visit, draft: lastPromptDraft(), state: state
        ))
    }

    func testPromptSnapshotEqualityIncludesVisitLeafAndExactUTF8Text() throws {
        let prompt = message(id: "u1", at: 1, text: "café")
        let replyA = message(id: "b1", role: .bot, at: 2, text: "answer one", parentId: "u1")
        let (state, bot) = try lastPromptState(messages: [prompt, replyA], scopedActions: true, leaf: "b1")
        let target = hostedPromptTarget(bot)
        let visit = UUID()
        let base = try XCTUnwrap(MacLastPrompt(target: target, visit: visit, draft: lastPromptDraft(), state: state))
        XCTAssertEqual(base, MacLastPrompt(target: target, visit: visit, draft: lastPromptDraft(), state: state))
        XCTAssertNotEqual(base, MacLastPrompt(target: target, visit: UUID(), draft: lastPromptDraft(), state: state))

        let beforeTyping = try XCTUnwrap(MacLastPrompt(
            target: target, visit: visit, draft: lastPromptDraft(), state: state, draftRevision: UUID()
        ))
        let afterClearing = try XCTUnwrap(MacLastPrompt(
            target: target, visit: visit, draft: lastPromptDraft(), state: state, draftRevision: UUID()
        ))
        XCTAssertNotEqual(beforeTyping, afterClearing)

        var changedText = state
        changedText.messages[bot.threadId] = [message(id: "u1", at: 1, text: "cafe\u{301}"), replyA]
        XCTAssertNotEqual(base, try XCTUnwrap(MacLastPrompt(target: target, visit: visit, draft: lastPromptDraft(), state: changedText)))

        var branchBot = bot
        branchBot.activeLeafId = "b2"
        var changedLeaf = CompanionState()
        changedLeaf.hydrate(Fleet(bots: [branchBot], groups: [], usesChronologicalTranscript: false))
        changedLeaf.messages[bot.threadId] = [prompt, replyA, message(id: "b2", role: .bot, at: 3, text: "answer two", parentId: "u1")]
        let leafSnapshot = MacLastPrompt(target: target, visit: visit, draft: lastPromptDraft(), state: changedLeaf)
        XCTAssertNotEqual(base, try XCTUnwrap(leafSnapshot))
    }
}
