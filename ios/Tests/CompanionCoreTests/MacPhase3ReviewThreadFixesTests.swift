import XCTest
import UserNotifications
@testable import CompanionCore

/// The Phase 3 review threads that landed on PR #1360.
///
/// Each test here is the regression guard for one review finding, so the
/// behavior the finding describes can never quietly go back.
final class MacPhase3ReviewThreadFixesTests: XCTestCase {

    // MARK: - Notify kinds

    /// A takeover frame asks for the person's hands, so it has to reach them.
    ///
    /// The harness's notify kinds are `approval`, `question`, `done`,
    /// `routine-failed` and `takeover`:  there is no `call` or `mention`
    /// kind on the wire.  `takeover` is the third person-blocking kind, and
    /// folding it into the normal-completion bucket meant a bot asking for
    /// the person's hands never showed a banner at all.
    func testTakeoverNotifyFramesReachThePersonAsAnOrdinaryBanner() {
        let takeover = NotificationFrame(
            kind: "takeover",
            botId: "b1",
            botName: "Monet",
            threadId: "t1",
            title: "Monet needs your hands",
            body: "asked you to take over"
        )
        let event = MacCandidateNotificationEvent(notificationFrame: takeover)
        XCTAssertEqual(
            event,
            .callOrMentionNeedsPerson(
                botId: "b1",
                botName: "Monet",
                threadId: "t1",
                message: "asked you to take over"
            )
        )
        XCTAssertTrue(event.requiresPersonAttention)

        // The two quiet kinds stay quiet.
        let done = NotificationFrame(
            kind: "done",
            botId: "b1",
            botName: "Monet",
            threadId: "t1",
            title: "Monet finished",
            body: "All done"
        )
        XCTAssertFalse(MacCandidateNotificationEvent(notificationFrame: done).requiresPersonAttention)
        let routineFailure = NotificationFrame(
            kind: "routine-failed",
            botId: "b1",
            botName: "Monet",
            threadId: "t1",
            title: "Monet's routine failed",
            body: "step 3 failed"
        )
        XCTAssertFalse(MacCandidateNotificationEvent(notificationFrame: routineFailure).requiresPersonAttention)

        // The banner is an ordinary one, the way the paired phone delivers a
        // takeover:  it asks for hands, not for an answer.
        let coordinator = MacNotificationCoordinator(initialPermission: .authorized)
        let decision = coordinator.handleEvent(event)
        guard case .deliver(let payload) = decision else {
            return XCTFail("Expected the takeover notification to be delivered")
        }
        XCTAssertEqual(payload.interruptionLevel, .active)
        XCTAssertEqual(payload.actionTitles, ["Open"])
        XCTAssertEqual(payload.threadId, "t1")
    }

    func testMacNotificationCategoriesOfferOnlyForegroundOpen() throws {
        let categories = MacNotificationCenter.categories()
        XCTAssertEqual(Set(categories.map(\.identifier)), [
            NotificationCategoryIdentifier.approval, NotificationCategoryIdentifier.question,
            NotificationCategoryIdentifier.update
        ])
        for category in categories {
            XCTAssertEqual(category.actions.map(\.identifier), [NotificationActionIdentifier.open])
            let action = try XCTUnwrap(category.actions.first)
            XCTAssertEqual(action.title, "Open")
            XCTAssertEqual(action.options, [.foreground])
            XCTAssertFalse(action is UNTextInputNotificationAction)
        }
    }

    func testNotificationClickRequiresTheSameSourceAndExactBotThread() throws {
        let id = UUID()
        let pinned = "server:\(UUID().uuidString)"
        let source = MacNotificationSource.server(recordID: id, pinnedHostID: pinned)
        let payload = notice(threadID: "detached")
        let info = MacNotificationCenter.userInfo(for: payload, source: source)
        XCTAssertEqual(Set(info.keys), ["botId", "threadId", "macNotificationSource"])
        let target = try openTarget(info)
        XCTAssertEqual(target.source, source)
        let bot = try notificationBot()
        XCTAssertEqual(target.conversation(source: source, bots: [bot], rooms: []), .bot(id: "b1", threadID: "detached"))
        XCTAssertNil(target.conversation(source: .nativeMac, bots: [bot], rooms: []))
        XCTAssertNil(target.conversation(source: .server(recordID: UUID(), pinnedHostID: pinned), bots: [bot], rooms: []))
        XCTAssertNil(target.conversation(
            source: .server(recordID: id, pinnedHostID: "server:\(UUID().uuidString)"), bots: [bot], rooms: []
        ))
        XCTAssertNil(target.conversation(source: source, bots: [], rooms: []))
        var foreign = bot
        foreign.id = "foreign"
        XCTAssertNil(target.conversation(source: source, bots: [foreign], rooms: []))
        XCTAssertNil(target.conversation(source: source, bots: [bot, foreign], rooms: []))
        var duplicateID = bot
        duplicateID.tasks = []
        XCTAssertNil(target.conversation(source: source, bots: [duplicateID, bot], rooms: []))
        var alternateSpelling = bot
        alternateSpelling.threadId = "e\u{0301}"
        let alias = try openTarget(MacNotificationCenter.userInfo(for: notice(threadID: "é"), source: source))
        XCTAssertNil(alias.conversation(source: source, bots: [alternateSpelling], rooms: []))
    }

    func testOpenRoutesARoomByThreadAndResponderMembership() throws {
        let source = MacNotificationSource.localHarness
        let info = MacNotificationCenter.userInfo(for: notice(threadID: "room-thread"), source: source)
        let target = try openTarget(info, action: NotificationActionIdentifier.open)
        let room = try notificationRoom()
        var bot = try notificationBot()
        XCTAssertEqual(target.conversation(source: source, bots: [bot], rooms: [room]), .room(id: "room-a"))
        // An advertised thread cannot be both a bot's and a room's conversation.
        bot.threadId = room.threadId
        XCTAssertNil(target.conversation(source: source, bots: [bot], rooms: [room]))
        var foreign = room
        foreign.memberIds = ["foreign"]
        XCTAssertNil(target.conversation(source: source, bots: [], rooms: [foreign]))
        XCTAssertNil(target.conversation(source: source, bots: [], rooms: [room, room]))
        XCTAssertNil(target.conversation(source: .nativeMac, bots: [], rooms: [room]))
    }

    func testLegacyAndMalformedClicksOnlyActivateAndOtherActionsAreIgnored() {
        let info = MacNotificationCenter.userInfo(for: notice(threadID: "detached"), source: .nativeMac)
        let defaultClick = UNNotificationDefaultActionIdentifier
        XCTAssertEqual(MacNotificationResponse(actionIdentifier: defaultClick, userInfo: [:]), .activate)
        var malformed = info
        malformed["threadId"] = "detached\0other"
        XCTAssertEqual(MacNotificationResponse(actionIdentifier: defaultClick, userInfo: malformed), .activate)
        malformed = info
        malformed["macNotificationSource"] = "server:missing"
        XCTAssertEqual(MacNotificationResponse(actionIdentifier: defaultClick, userInfo: malformed), .activate)
        for action in [NotificationActionIdentifier.approve, NotificationActionIdentifier.deny, NotificationActionIdentifier.reply,
                       UNNotificationDismissActionIdentifier, "unknown"] {
            XCTAssertNil(MacNotificationResponse(actionIdentifier: action, userInfo: info))
        }
    }

    func testStartupClickIsConsumedOnceOnlyOnTheMatchingBaseline() throws {
        let source = MacNotificationSource.nativeMac
        let generation = UUID()
        let target = try notificationTarget(threadID: "detached", source: source)
        var matching = MacNotificationPendingOpen()
        matching.receive(target)
        matching.begin(source: source, generation: generation)
        XCTAssertEqual(matching.finish(source: source, generation: generation), target)
        matching.receive(target)
        XCTAssertNil(matching.finish(source: source, generation: generation))

        var other = MacNotificationPendingOpen()
        other.receive(target)
        other.begin(source: .localHarness, generation: generation)
        XCTAssertNil(other.finish(source: .localHarness, generation: generation))
        var disconnected = MacNotificationPendingOpen()
        disconnected.begin(source: source, generation: generation)
        disconnected.receive(target)
        disconnected.cancel()
        XCTAssertNil(disconnected.finish(source: source, generation: generation))
        var missing = MacNotificationPendingOpen()
        missing.receive(target)
        missing.begin(source: nil, generation: generation)
        XCTAssertNil(missing.finish(source: source, generation: generation))
    }

    func testReconnectRetainsLatestClickAcrossRetriesButOnlyWithinTheTimeLimit() throws {
        let source = MacNotificationSource.localHarness
        let generation = UUID()
        let first = try notificationTarget(threadID: "first", source: source)
        let latest = try notificationTarget(threadID: "latest", source: source)
        let now = ContinuousClock.now
        var pending = MacNotificationPendingOpen()
        pending.begin(source: source, generation: generation, now: now)
        XCTAssertNil(pending.finish(source: source, generation: generation, now: now))

        pending.begin(source: source, generation: generation, now: now)
        pending.receive(first, now: now)
        pending.receive(latest, now: now.advanced(by: .seconds(1)))
        pending.begin(source: source, generation: generation, now: now.advanced(by: .seconds(45)))
        XCTAssertEqual(pending.finish(source: source, generation: generation, now: now.advanced(by: .seconds(59))), latest)
        XCTAssertNil(pending.finish(source: source, generation: generation, now: now.advanced(by: .seconds(59))))

        pending.begin(source: source, generation: generation, now: now)
        pending.receive(first, now: now)
        pending.begin(source: source, generation: generation, now: now.advanced(by: .seconds(59)))
        XCTAssertNil(pending.finish(source: source, generation: generation, now: now.advanced(by: .seconds(60))))
    }

    func testReconnectDiscardsCrossHostAndActivateOnlyClicksAndFencesAbandonedGenerations() throws {
        let id = UUID()
        let source = MacNotificationSource.server(recordID: id, pinnedHostID: "server:\(UUID().uuidString)")
        let replacedHost = MacNotificationSource.server(recordID: id, pinnedHostID: "server:\(UUID().uuidString)")
        let target = try notificationTarget(threadID: "detached", source: source)
        let foreign = try notificationTarget(threadID: "detached", source: replacedHost)
        let old = UUID()
        let current = UUID()
        var pending = MacNotificationPendingOpen()
        pending.begin(source: source, generation: old)
        pending.receive(target)
        pending.begin(source: source, generation: current)
        XCTAssertNil(pending.finish(source: source, generation: current))

        pending.begin(source: source, generation: current)
        pending.receive(target)
        XCTAssertNil(pending.finish(source: source, generation: old))
        XCTAssertEqual(pending.finish(source: source, generation: current), target)

        pending.begin(source: source, generation: current)
        pending.receive(target)
        pending.receive(foreign)
        XCTAssertNil(pending.finish(source: source, generation: current))

        pending.begin(source: source, generation: current)
        pending.receive(target)
        pending.receive(nil)
        XCTAssertNil(pending.finish(source: source, generation: current))

        pending.begin(source: source, generation: current)
        pending.receive(target)
        XCTAssertNil(pending.finish(source: replacedHost, generation: current))
    }

    private func notificationTarget(threadID: String, source: MacNotificationSource) throws -> MacNotificationOpenTarget {
        try openTarget(MacNotificationCenter.userInfo(for: notice(threadID: threadID), source: source))
    }

    private func notice(threadID: String) -> MacDeliverableNotification {
        MacDeliverableNotification(
            identifier: "fixture", title: "Fixture", body: "Fixture", categoryIdentifier: "fixture", actionTitles: [],
            supportsInlineTextReply: false, threadId: threadID, botId: "b1", requestId: "unrouted-request"
        )
    }

    private func openTarget(_ info: [String: String], action: String = UNNotificationDefaultActionIdentifier) throws -> MacNotificationOpenTarget {
        guard case .open(let target) = MacNotificationResponse(actionIdentifier: action, userInfo: info) else {
            throw NSError(domain: "Fixture did not decode as an open response", code: 1)
        }
        return target
    }

    private func notificationBot() throws -> Bot {
        try JSONDecoder().decode(Bot.self, from: Data(#"""
        {"id":"b1","threadId":"main","name":"Fixture","title":"Assistant","description":"","notifications":true,
         "color":"#3366ff","unread":false,"modelSelection":{"instanceId":"claude","model":"sonnet"},"createdAt":1,
         "tasks":[{"threadId":"detached","title":"Detached","createdAt":2}]}
        """#.utf8))
    }

    private func notificationRoom() throws -> Room {
        try JSONDecoder().decode(Room.self, from: Data(#"""
        {"id":"room-a","threadId":"room-thread","name":"Room","memberIds":["b1"],
         "defaultResponder":{"kind":"mentions"},"bulletin":"","unread":false,"createdAt":1}
        """#.utf8))
    }

    // MARK: - Composer dictation

    /// The composer is live while dictation runs, and the stop never
    /// overwrites what the user has.
    func testComposerDictationMirrorsPartialsAndStopKeepsTheUsersEdits() {
        let engine = MacVoiceEngine()
        let attempt = engine.beginStart(mode: .composerDictation, currentDraft: "Hello")
        engine.completeStartPermissionGrant(attemptId: attempt, micGranted: true, speechGranted: true)
        engine.receivePartialTranscript("world", audioLevel: 0.5)

        // The live draft is what the composer shows:  the text typed before
        // the microphone went on, then the latest partial.
        XCTAssertEqual(engine.liveComposerDraft, "Hello world")

        engine.receivePartialTranscript("world how are you", audioLevel: 0.5)
        XCTAssertEqual(engine.liveComposerDraft, "Hello world how are you")

        // The user keeps typing after the last partial.
        let liveText = "Hello world how are you and a typed edit"
        XCTAssertEqual(
            engine.tapMicrophoneButtonReportingOutcome(
                mode: .composerDictation,
                currentDraft: liveText
            ),
            .stoppedCapture
        )
        XCTAssertEqual(engine.state, .idle)

        // The stop never writes the engine's rebased draft over the text the
        // user actually has.
        XCTAssertEqual(engine.composerDraftAfterTap(incomingDraft: liveText), liveText)

        // Nothing is live once the capture stopped.
        XCTAssertNil(engine.liveComposerDraft)
    }

    /// A recognizer that fails or finishes ends the capture on its own, so
    /// the engine has to leave the recording state by itself.
    func testACaptureThatEndsOnItsOwnLeavesTheRecordingState() {
        let engine = MacVoiceEngine()
        let attempt = engine.beginStart(mode: .composerDictation, currentDraft: "Keep this text")
        engine.completeStartPermissionGrant(attemptId: attempt, micGranted: true, speechGranted: true)
        engine.receivePartialTranscript("discarded partial", audioLevel: 0.5)
        XCTAssertTrue(engine.isMicrophoneHardwareOpen)

        engine.handleCaptureEnded(.recognitionFailed)
        XCTAssertEqual(engine.state, .failed(.recognitionFailedMidSession))
        XCTAssertFalse(engine.isMicrophoneHardwareOpen)
        // The failure restores the draft the user had before dictating.
        XCTAssertEqual(engine.currentDraft, "Keep this text")

        // A completed capture keeps its transcript and returns to idle.
        let completed = MacVoiceEngine()
        let completedAttempt = completed.beginStart(mode: .composerDictation, currentDraft: "Hello")
        completed.completeStartPermissionGrant(
            attemptId: completedAttempt,
            micGranted: true,
            speechGranted: true
        )
        completed.receivePartialTranscript("world", audioLevel: 0.5)
        completed.handleCaptureEnded(.completed)
        XCTAssertEqual(completed.state, .idle)
        XCTAssertFalse(completed.isMicrophoneHardwareOpen)
        XCTAssertEqual(completed.currentDraft, "Hello world")
    }

    // MARK: - System surface throttle

    /// A deferred rebuild advances the throttle, so the next frame does not
    /// schedule another rebuild straight away.
    func testTheSurfaceSyncThrottleAdvancesOnADeferredRebuild() {
        let start = Date(timeIntervalSince1970: 1_000)
        var throttle = MacSystemSurfaceSyncThrottle()

        // Nothing has been rebuilt yet, so the first request runs now.
        XCTAssertEqual(throttle.action(for: start, force: false), .syncNow)
        throttle.recordSync(at: start)

        // Inside the throttle window the request is deferred.
        XCTAssertEqual(
            throttle.action(for: start.addingTimeInterval(0.1), force: false),
            .scheduleDeferred
        )

        // The deferred rebuild advances the throttle as well, so the next
        // frame does not schedule another rebuild straight away.
        throttle.recordSync(at: start.addingTimeInterval(0.2))
        XCTAssertEqual(
            throttle.action(for: start.addingTimeInterval(0.25), force: false),
            .scheduleDeferred
        )
        // Once the window has passed, the next frame rebuilds again.
        XCTAssertEqual(
            throttle.action(for: start.addingTimeInterval(0.45), force: false),
            .syncNow
        )

        // A forced rebuild always runs now.
        XCTAssertEqual(throttle.action(for: start, force: true), .syncNow)
    }

    // MARK: - Menubar thread pin

    /// A menubar pick pins its thread until the sidebar moves on.
    func testAMenubarThreadPinIsDroppedWhenTheSidebarMovesOn() {
        var pin = MacWaitingThreadPin()
        pin.pin(threadId: "thread-a", botId: "bot-a")
        XCTAssertEqual(pin.threadId, "thread-a")

        // Picking the same bot again keeps the pin.
        XCTAssertFalse(pin.dropIfSelectionMoved(toBotId: "bot-a"))
        XCTAssertEqual(pin.threadId, "thread-a")

        // Picking another bot releases it.
        XCTAssertTrue(pin.dropIfSelectionMoved(toBotId: "bot-b"))
        XCTAssertNil(pin.threadId)
        XCTAssertNil(pin.botId)

        // A room pick releases it as well.
        pin.pin(threadId: "thread-c", botId: "bot-c")
        XCTAssertTrue(pin.dropIfSelectionMoved(toBotId: nil))
        XCTAssertNil(pin.threadId)
    }

    // MARK: - On-screen suppression

    /// A banner is only suppressed for the thread on screen while the app is
    /// actually in front.
    func testTheOnScreenThreadIsOnlySuppressedWhileTheAppIsInFront() {
        let coordinator = MacNotificationCoordinator(initialPermission: .authorized)
        coordinator.activeOnScreenThreadId = "thread-on-screen"

        // The app is in the background, so the banner still arrives.
        coordinator.isMainWindowVisibleAndFocused = false
        let backgroundDecision = coordinator.handleEvent(
            .botNeedsApproval(
                botId: "b1",
                botName: "Monet",
                threadId: "thread-on-screen",
                requestId: "req-1",
                summary: "Run git push"
            )
        )
        guard case .deliver = backgroundDecision else {
            return XCTFail("Expected the banner to be delivered while the app is in the background")
        }

        // The app is in front with that thread on screen, so the banner
        // would be noise on top of the card.
        coordinator.isMainWindowVisibleAndFocused = true
        XCTAssertEqual(
            coordinator.handleEvent(
                .botNeedsApproval(
                    botId: "b1",
                    botName: "Monet",
                    threadId: "thread-on-screen",
                    requestId: "req-2",
                    summary: "Run git push"
                )
            ),
            .suppressedAlreadyOnScreen
        )
    }

    /// The on-screen flag needs both the window on screen and the app in
    /// front.
    func testTheOnScreenFlagNeedsBothTheWindowAndTheApp() {
        XCTAssertTrue(
            MacMainWindowFocus.isVisibleAndFocused(windowIsVisible: true, applicationIsActive: true)
        )
        XCTAssertFalse(
            MacMainWindowFocus.isVisibleAndFocused(windowIsVisible: true, applicationIsActive: false)
        )
        XCTAssertFalse(
            MacMainWindowFocus.isVisibleAndFocused(windowIsVisible: false, applicationIsActive: true)
        )
        XCTAssertFalse(
            MacMainWindowFocus.isVisibleAndFocused(windowIsVisible: false, applicationIsActive: false)
        )
    }
}
