// One conversation: the transcript, the approval cards, and the composer.
//
// The transcript is whatever the harness folded — settled text, tool chips,
// option cards, screenshots. This renders those and nothing else; it does
// not re-derive anything from provider events, because the server already
// did that and having two folds is how two clients start disagreeing.
import SwiftUI
import CompanionCore
// Unconditional, because the uses below are: `Color(uiColor:)` and
// `UIImage(data:)` are reached on every path through this file. A
// `canImport` guard around the import alone does not make the file portable
// — it only moves the failure from "no such module" to "no such type", and
// hides that this view is iOS-only behind something that looks like it
// isn't. The App target is iOS; CompanionCore is where the portable half
// lives.
import UIKit
import ImageIO
import AVFoundation
import PhotosUI
import UniformTypeIdentifiers

struct ChatView: View {
    let chat: Chat
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var draft = ""
    @State private var draftVoiceOwner = UUID()
    @State private var isChatVisible = false
    @State private var pendingAttachments: [PendingChatAttachment] = []
    @State private var pendingAttachmentsGeneration: Int?
    @State private var nativeFileDraft: NativeFileDraft?
    @State private var showingTasks = false
    @State private var showingRoutines = false
    @State private var showingComputer = false
    @State private var showingVoiceCall = false
    @State private var showingPlus = false
    @State private var showingProfile = false
    @State private var botProfilePresentation: BotProfilePresentation?
    @State private var showCommandHUD = false
    @State private var pickingPhoto = false
    @State private var photoPickerGeneration: Int?
    @State private var photoItem: PhotosPickerItem?
    @State private var pickingFile = false
    @State private var filePickerDestination: FilePickerDestination?
    @State private var readingNativeFile = false
    @State private var sending = false
    @State private var recordingCapabilityTask: Task<Void, Never>?
    @State private var shareFile: ShareFile?
    @State private var imagePreview: PhoneConversationImageGallery.Request?
    @State private var documentFeedback: Session.DocumentFeedbackTarget?
    @State private var transcriptShareTask: Task<Void, Never>?
    @State private var hostedReply: Session.HostedReplyDestination?
    @State private var conversationEdit: ConversationEdit?
    @State private var conversationEditText = ""
    @State private var conversationEditError: String?
    @State private var conversationActionTask: Task<Void, Never>?
    @State private var conversationOperationID: UUID?
    @State private var lastConversationAttempt: ConversationAttempt?
    @State private var composerFocusAfterPlusDismiss = false
    @State private var composerFocused = false
    @StateObject private var dictation = SpeechDictation()
    /// Whether the transcript follows the newest message.  Off while the
    /// reader is scrolled up, so arriving text never moves what they are
    /// reading; `BottomFollow` holds the rules.
    @State private var follow = BottomFollow()
    @State private var scrollTracker = TranscriptScrollTracker()
    /// Bumped to ask the transcript for the newest message from outside the
    /// scroll reader, such as a send that never gets as far as a pending row.
    @State private var bottomScrollRequest = 0
    /// Older messages are loading above the reader.  The size-change anchor
    /// stays on the bottom while they land, which is what keeps the rows on
    /// screen in place.
    @State private var prepending = false

    private struct NativeFileDraft {
        let selection: PendingChatAttachment
        let origin: Session.TranscriptTarget
    }

    private enum FilePickerDestination {
        case hosted(Int)
        case native(Session.TranscriptTarget)

        var allowsMultipleSelection: Bool {
            if case .hosted = self { return true }
            return false
        }
    }

    /// The live bubble's scroll target. A constant because there is at most
    /// one per chat and it has no message id to borrow.
    static let liveBubbleId = "companion.live"

    /// A scroll target at the very end of the transcript, under the live
    /// row.  It is only ever scrolled to.  Nothing reads whether it is on
    /// screen: inside an eager `VStack` it always counts as appeared, which
    /// is why the old onAppear/onDisappear "at bottom" guard never worked.
    static let bottomId = "companion.bottom"

    /// iOS 17 lacks scroll phases and per-role anchors, so it follows with a
    /// drag gesture and a content probe instead.  The deployment floor is
    /// now iOS 27, so only the DEBUG `-legacy-follow` flag reaches that
    /// path.  It can check the opening position and the repin: from iOS 18
    /// on, a simultaneous drag gesture stops the scroll view itself from
    /// scrolling, so stopping follow and scrolling up were never checkable
    /// without a real iOS 17 runtime or device.
    private var useLegacyFollow: Bool {
#if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-legacy-follow") { return true }
#endif
        if #available(iOS 18.0, *) { return false }
        return true
    }

    /// What sits after the last settled row while the bot works.
    private var liveRow: BottomFollow.LiveRow {
        bottomLiveRow(
            streaming: session.state.streaming[displayedThreadId],
            reasoning: session.state.reasoning[displayedThreadId],
            viewingOther: viewingOther,
            busy: current.busy
        )
    }

    /// The bot whose reply is streaming: the chat's bot, or in a room the
    /// member holding the turn.
    private var liveSender: Bot? {
        switch current {
        case let .bot(bot): return bot
        case let .room(room): return room.busyBotId.flatMap { session.state.bot($0) }
        }
    }

    /// Whether this is a shared room, where the jobs list names each member.
    private var isRoomChat: Bool {
        if case .room = current { return true }
        return false
    }

    /// The live chat record, so busy/unread stay current as frames land.
    private var current: Chat {
        switch chat {
        case let .bot(bot): return session.state.bot(bot.id).map(Chat.bot) ?? chat
        case let .room(room):
            return session.state.rooms.first { $0.id == room.id }.map(Chat.room) ?? chat
        }
    }

    /// A bot receives a new thread when its task changes. Navigation keeps
    /// the original Chat value, so every transcript lookup must follow the
    /// live record instead of the snapshot that opened this screen.
    private var threadId: String { current.threadId }

    /// The thread open for reading when it is not the bot's active one
    /// (Slice 0: browse a retained thread while the bot works). Nil on the
    /// active thread, for rooms, and for a pin that outlived its task.
    private var viewedThreadId: String? {
        guard case let .bot(bot) = current else { return nil }
        return session.state.viewingThreadId(forBotId: bot.id)
    }

    /// Whether a non-active thread on screen can receive sends (`BF-2726`),
    /// matching `MacSession.viewedThreadSendRoute` and `ConversationSendRoute`.
    private var viewedThreadSendRoute: ConversationSendRoute? {
        guard case .bot = current, viewedThreadId != nil else { return nil }
        return ConversationSendRoute.route(
            hasHarness: session.hasHarnessClient,
            busy: current.busy,
            supportsDirectConversationSend: session.supportsDirectConversationSend,
            requiresActiveConversation: dictation.recordedWAV != nil
        )
    }

    /// True when the composer should be shown for the conversation on screen.
    private var canShowComposerForDisplayedThread: Bool {
        !displayingArchive && (!viewingOther || viewedThreadSendRoute != .readOnly)
    }

    private var displayingArchive: Bool {
        guard case let .bot(bot) = current else { return false }
        return bot.tasks?.contains(where: { $0.threadId == displayedThreadId && $0.archivedAt != nil }) == true
    }

    /// True when the user is viewing a retained (non-active) thread.
    private var viewingOther: Bool { viewedThreadId != nil }

    /// The transcript on screen: the viewed thread's own page while
    /// browsing, the active thread's otherwise.
    private var displayedThreadId: String { viewedThreadId ?? threadId }

    private var messages: [Message] {
        session.state.visibleTranscript(forThread: displayedThreadId)
    }

    /// Facts for the conversation on screen. Viewing another thread does not
    /// claim that thread is the one working.
    private var threadFacts: ThreadChatFacts.Strip {
        let task: BotTask?
        let bot: Bot?
        let room: Room?
        switch current {
        case let .bot(currentBot):
            bot = currentBot
            room = nil
            task = ThreadChatFacts.task(in: currentBot.tasks, threadId: displayedThreadId)
        case let .room(currentRoom):
            bot = nil
            room = currentRoom
            task = ThreadChatFacts.task(in: currentRoom.tasks, threadId: displayedThreadId)
        }
        let selection = bot.flatMap { BotConversationModelSelection.selection(for: $0, inThread: displayedThreadId) }
        let engine = selection.flatMap { selection in
            session.instanceDriverKinds[selection.instanceId].map {
                ProviderMarkRouting.displayName(for: $0, model: selection.model)
            }
        }
        let streaming = !(session.state.streaming[displayedThreadId] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty
        let status = (streaming || !viewingOther)
            ? ThreadChatFacts.turnLabel(streaming: streaming, busy: !viewingOther && current.busy)
            : nil
        let started = ThreadChatFacts.startedDate(of: task)?.formatted(date: .abbreviated, time: .shortened)
        let hasRoute = session.transcriptTarget(for: current, threadID: displayedThreadId) != nil
        let sending = ThreadChatFacts.sendAvailability(
            task: task, showsComposer: canShowComposerForDisplayedThread, hasRoute: hasRoute,
            connected: session.status == .live, isOff: current.isOff
        )
        return ThreadChatFacts.make(
            status: status,
            model: selection?.model,
            engine: engine,
            task: task,
            startedText: started,
            destinationDetails: ThreadChatFacts.destinationDetails(
                hostName: hasRoute ? session.dialedChatHostName : nil,
                chatName: current.name,
                threadID: displayedThreadId,
                threadTitle: task?.title,
                bot: bot,
                room: hasRoute && session.status == .live ? room : nil,
                roomBots: session.state.bots,
                driverKinds: hasRoute ? session.instanceDriverKinds : [:],
                sending: sending
            )
        )
    }

    private struct BotProfilePresentation {
        let bot: Bot
        let target: Session.BotProfileTarget?
    }

    private func openProfile() {
        if case .bot(let bot) = current {
            botProfilePresentation = BotProfilePresentation(bot: bot, target: session.botProfileTarget(for: bot))
        } else {
            botProfilePresentation = nil
        }
        showingProfile = true
    }

    /// Unread elsewhere — what the back pill's badge counts, like Messages.
    private var unreadElsewhere: Int {
        let mine = current.unread ? 1 : 0
        return max(0, session.state.unreadCount - mine)
    }

    /// The provider driving this chat's current model, for the header's
    /// logo badge.  Rooms have many bots and no single current model, so
    /// this is `nil` (and the badge renders nothing) for anything but a
    /// single bot chat.  Prefers the active task's override when present —
    /// matching `task.modelSelection ?? bot.modelSelection` on the server —
    /// then joins through the cached instanceId -> driverKind map on
    /// `Session` rather than parsing `instanceId`, which is operator-named
    private var currentModelSelection: ModelSelection? {
        guard case let .bot(bot) = current else { return nil }
        return BotConversationModelSelection.selection(for: bot, inThread: threadId)
    }

    private var currentDriverKind: String? {
        guard let selection = currentModelSelection else { return nil }
        // Instance IDs are caller-chosen labels, not provider kinds. If the
        // registry is cold, omit the mark rather than guessing a provider.
        return session.instanceDriverKinds[selection.instanceId]
    }

    private var mentionTrigger: (trigger: String, query: String, start: Int)? {
        guard !draft.isEmpty else { return nil }
        let validDelimiters: Set<Character> = [" ", "\n", "(", "[", "\"", "'", "“", "‘"]
        var lastAt = -1
        var lastHash = -1
        let chars = Array(draft)
        for i in 0..<chars.count {
            let c = chars[i]
            if c == "@" && (i == 0 || validDelimiters.contains(chars[i - 1])) {
                lastAt = i
            } else if c == "#" && (i == 0 || validDelimiters.contains(chars[i - 1])) {
                lastHash = i
            } else if c == " " || c == "\n" {
                if lastAt != -1 && i > lastAt { lastAt = -1 }
                if lastHash != -1 && i > lastHash { lastHash = -1 }
            }
        }
        let start = max(lastAt, lastHash)
        guard start != -1 else { return nil }
        let trigger = String(chars[start])
        let query = String(chars[(start + 1)...])
        guard query.count <= 30 else { return nil }
        return (trigger: trigger, query: query, start: start)
    }

    /// VoiceOver for the header identity button. The explicit button label
    /// replaces child accessibility content, so the provider mark and the
    /// connection state must be named here or they would become silent chrome.
    private var headerProfileAccessibilityLabel: String {
        let bypass = headerShowsBypass ? ", Bypass Permissions is on" : ""
        if let currentDriverKind {
            return "Open \(current.name) profile, \(ProviderMarkView.displayName(for: currentDriverKind, model: currentModelSelection?.model))\(bypass). \(headerConnectionStatus.text)"
        }
        return "Open \(current.name) profile\(bypass). \(headerConnectionStatus.text)"
    }

    /// A bot with Bypass Permissions on carries a mark beside its name.  A room
    /// has no switch of its own: each member keeps theirs.
    private var headerShowsBypass: Bool {
        if case let .bot(bot) = current { return bot.bypassPermissions == true }
        return false
    }

    /// Whether the phone is talking to the Mac, in the words a person would
    /// use.  The same vocabulary as the chat list's header, so the two never
    /// describe one connection two different ways.
    ///
    /// A lost connection outranks a working turn on purpose: "Working" claims
    /// a reply is still coming, which is exactly what a dropped connection
    /// denies, so showing it over a dead link is the one wrong answer here.
    private var headerConnectionStatus: (text: String, systemImage: String, tint: Color, settled: Bool) {
        switch session.status {
        case .live where current.busy:
            return ("Working", "ellipsis", BotPalette.color(current.color), true)
        case .live:
            return ("Connected", "checkmark.circle.fill", .green, true)
        case .connecting:
            return ("Connecting…", "arrow.triangle.2.circlepath", .orange, false)
        case .offline:
            return ("Reconnecting…", "wifi.exclamationmark", .orange, false)
        case .macOffline:
            return session.isUsingDirectServerRoute
                ? ("Server offline", "server.rack", .red, false)
                : ("Mac offline", "desktopcomputer", .red, false)
        case .unauthorized:
            return ("Unpaired", "link.badge.plus", .red, false)
        case .unpaired:
            return ("Not paired", "link.badge.plus", .secondary, false)
        }
    }

    /// The header's connection mark, beside the bot's name.  A label, not a
    /// control: it lives inside the identity button, and a button inside a
    /// button never receives the tap — the outer one takes every one — while
    /// VoiceOver reads the pair as something neither of them is.  Recovery is
    /// the reconnect loop's job, and a dead link already raises the app's
    /// own error banner.
    private var headerConnectionMark: some View {
        let status = headerConnectionStatus
        return HStack(spacing: 4) {
            Image(systemName: status.systemImage)
                .font(.scaled(10, weight: .bold, relativeTo: .caption2))
                .symbolEffect(.pulse, options: .repeating, isActive: !status.settled)
            Text(status.text)
                .font(.scaled(12, weight: .medium, relativeTo: .caption))
                .lineLimit(1)
                .monospacedDigit()
        }
        .foregroundStyle(status.tint)
        // The identity button carries an explicit label that already names the
        // state, so letting this one speak too would read it out twice.
        .accessibilityHidden(true)
    }

    var body: some View {
        let initialTranscript = session.transcriptTarget(for: current, threadID: threadId)
        VStack(spacing: 0) {
            transcriptColumn
            ThreadFactsStrip(facts: threadFacts)
            if case let .bot(bot) = current {
                ContextMeterStrip(bot: bot, threadId: displayedThreadId, viewingOther: viewingOther)
            }
            // While the Mac holds new work for an update, a message sent now
            // is saved and runs after the restart; this says so.
            UpdateHoldNotice()
            // A viewed non-active thread keeps its own send route (`BF-2726`):
            // while the bot works elsewhere, sends queue on the viewed thread;
            // when idle, sending switches to the viewed thread automatically.
            if canShowComposerForDisplayedThread {
                // An Off bot refuses every new turn, so the input is replaced by
                // the way out of that state.  The transcript above stays as it was.
                if current.isOff, case let .bot(bot) = current {
                    offComposer(for: bot)
                } else {
                    if let unsent = session.rejectedSendDraft(for: current, threadID: displayedThreadId) {
                        Button("Restore Unsent Draft") { restoreRejectedDraft(unsent.id) }
                            .buttonStyle(.bordered)
                            .font(.footnote)
                            .disabled(!canRestoreRejectedDraft)
                    }
                    composer
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
#if DEBUG
        .background {
            if let probe = ChatFirstKeystrokeProbe.matching(session: session, threadID: displayedThreadId) {
                ChatFirstKeystrokeProbe.WindowMarker(probe: probe)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
#endif
        .overlay(alignment: .bottom) { plusSheet }
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        // A transcript that stops growing at AX3 is unreadable for the
        // readers who turned Dynamic Type up in the first place, and bot
        // text used to be pinned outright.  AX5 is the last step; the
        // bubbles reflow rather than truncate.
        .dynamicTypeSize(...DynamicTypeSize.accessibility5)
        .photosPicker(isPresented: $pickingPhoto, selection: $photoItem, matching: .images)
        .onChange(of: photoItem) { _, item in
            guard let item, let generation = photoPickerGeneration else { return }
            Task { await addPhoto(item, on: generation); photoItem = nil }
        }
        .fileImporter(
            isPresented: $pickingFile,
            allowedContentTypes: [.item],
            allowsMultipleSelection: filePickerDestination?.allowsMultipleSelection == true,
            onCompletion: handleFilePicker
        )
        .navigationDestination(isPresented: $showingComputer) {
            if case let .bot(bot) = current { ComputerView(bot: bot) }
        }
        .navigationDestination(isPresented: $showingVoiceCall) {
            VoiceCallView(call: VoiceCall(chat: current, botName: current.name, session: session))
        }
        .task(id: initialTranscript) {
            // Hydration now carries only one message per thread to avoid
            // blocking the main thread with bulk text layout at launch.
            // Load the full initial page here, the first time this chat is
            // opened, so the transcript is complete before the user scrolls.
            if let initialTranscript {
                if current.unread { await session.markRead(in: initialTranscript) }
                await session.loadInitialMessages(in: initialTranscript)
            }
#if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-open-plus") { showingPlus = true }
            if ProcessInfo.processInfo.arguments.contains("-open-profile") { openProfile() }
            // Opens the voice call screen directly (with -voice-fixture, on
            // the scripted session) for layout verification without tapping
            // through chat.
            if ProcessInfo.processInfo.arguments.contains("-open-voice-call") { showingVoiceCall = true }
            // Raises the keyboard on open, for checking that the composer
            // clears it: the transcript has to stay visible above the
            // keyboard rather than behind it.
            if ProcessInfo.processInfo.arguments.contains("-open-composer") { composerFocused = true }
#endif
        }
        .onChange(of: current.unread) { _, unread in
            if unread, let initialTranscript { Task { await session.markRead(in: initialTranscript) } }
        }
        .onAppear {
            isChatVisible = true
            NotificationCoordinator.shared.viewingThreadId = displayedThreadId
        }
        .onChange(of: threadId) { _, newId in
            recordingCapabilityTask?.cancel()
            dictation.stop()
            NotificationCoordinator.shared.viewingThreadId = newId
            // `.id(threadId)` rebuilds the scroll view, but this state lives
            // on ChatView and would carry over to the new thread.
            follow = BottomFollow()
            scrollTracker.reset()
        }
        // Entering or leaving a viewed thread moves the reader to its own
        // transcript, so the follow state starts over rather than carrying
        // the other thread's position across.
        .onChange(of: viewedThreadId) { _, newId in
            recordingCapabilityTask?.cancel()
            NotificationCoordinator.shared.viewingThreadId = newId ?? threadId
            follow = BottomFollow()
            scrollTracker.reset()
        }
        .onChange(of: Data(displayedThreadId.utf8)) { _, _ in
            transcriptShareTask?.cancel()
            session.stopDraftVoice(owner: draftVoiceOwner)
        }
        .onChange(of: session.transcriptExportRoute) { _, _ in
            transcriptShareTask?.cancel()
        }
        .onDisappear {
            recordingCapabilityTask?.cancel()
            transcriptShareTask?.cancel()
            cancelConversationAction()
            session.stopDraftVoice(owner: draftVoiceOwner)
            isChatVisible = false
            dictation.stop()
            if NotificationCoordinator.shared.viewingThreadId == displayedThreadId {
                NotificationCoordinator.shared.viewingThreadId = nil
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                session.stopDraftVoice(owner: draftVoiceOwner)
                recordingCapabilityTask?.cancel()
                dictation.stop()
                // ChatView stays mounted while backgrounded, so onDisappear
                // never clears this — without clearing, same-thread APNs/SSE
                // banners are suppressed for the linger window.
                if NotificationCoordinator.shared.viewingThreadId == displayedThreadId {
                    NotificationCoordinator.shared.viewingThreadId = nil
                }
            } else {
                NotificationCoordinator.shared.viewingThreadId = displayedThreadId
            }
        }
        .onChange(of: session.chatRouteGeneration) { _, _ in
            session.stopDraftVoice(owner: draftVoiceOwner)
            recordingCapabilityTask?.cancel()
            if dictation.isStarting || dictation.isListening { dictation.stop() }
        }
        .onChange(of: fileDraftMoved) { _, moved in
            guard moved, let file = nativeFileDraft, fileDraftMoved else { return }
            // This local caption and file belong to the previous composer.
            // A removed pairing cannot reclaim either from the session.
            session.parkFileDraft(file.selection, text: draft, from: file.origin)
            nativeFileDraft = nil
            draft = ""
        }
        .onChange(of: session.chatDraftRecoveryGeneration) { _, generation in
            if !pendingAttachments.isEmpty, pendingAttachmentsGeneration != generation { clearPendingAttachments() }
        }
        .onChange(of: showingComputer) { _, shown in
            if shown {
                session.stopDraftVoice(owner: draftVoiceOwner)
                recordingCapabilityTask?.cancel()
                dictation.stop()
            }
        }
        .onChange(of: draft) { _, _ in session.stopDraftVoice(owner: draftVoiceOwner) }
        .onChange(of: showingVoiceCall) { _, shown in
            if shown { session.stopDraftVoice(owner: draftVoiceOwner) }
        }
        .onChange(of: canShowComposerForDisplayedThread && !current.isOff) { _, visible in
            if !visible { session.stopDraftVoice(owner: draftVoiceOwner) }
        }
        .onChange(of: showingTasks) { _, shown in
            if shown {
                session.stopDraftVoice(owner: draftVoiceOwner)
                recordingCapabilityTask?.cancel()
                dictation.stop()
            }
        }
        .onChange(of: showingProfile) { _, shown in
            if shown {
                session.stopDraftVoice(owner: draftVoiceOwner)
                dictation.stop()
            }
        }
        .onChange(of: showingPlus) { wasShowing, shown in
            if shown { dictation.stop() }
            if ComposerSendRecovery.shouldReassertComposerFocusAfterPlusDismisses(
                wasShowingPlus: wasShowing,
                isShowingPlus: shown,
                focusAfterDismiss: composerFocusAfterPlusDismiss
            ) {
                composerFocusAfterPlusDismiss = false
                composerFocused = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey]
            let value = (raw as? NSNumber)?.uintValue ?? (raw as? UInt)
            if value == AVAudioSession.InterruptionType.began.rawValue {
                dictation.stop()
            }
        }
        .onChange(of: dictation.transcript) { _, spoken in
            draft = Dictation.draft(base: dictation.base, transcript: spoken)
        }
        .onChange(of: dictation.isListening) { _, listening in
            if listening { composerFocused = false }
        }
        .sheet(isPresented: $showingTasks) {
            if case let .bot(bot) = current {
                TaskManagerView(bot: bot)
            } else if case let .room(room) = current {
                RoomTaskManagerView(room: room)
            }
        }
        .navigationDestination(isPresented: $showingRoutines) {
            TasksRoutinesView()
        }
        // Deleting the chat from its profile closes the sheet first; the
        // chat itself closes once the sheet is gone.
        .sheet(isPresented: $showingProfile, onDismiss: {
            botProfilePresentation = nil
            closeIfGone()
        }) {
            if let presentation = botProfilePresentation {
                AgentProfileView(bot: presentation.bot, target: presentation.target)
            } else if case let .room(room) = current {
                GroupProfileView(room: room)
            }
        }
        .sheet(item: $shareFile) { file in
            ActivityShareSheet(file: file) {
                if shareFile?.id == file.id { shareFile = nil }
            }
        }
        .sheet(item: $documentFeedback) { target in
            DocumentFeedbackView(target: target)
        }
        .sheet(item: $hostedReply) { destination in
            HostedReplySheet(target: destination.reply) { text, requestID in
                try await session.sendHostedReply(text, to: destination, requestID: requestID)
            }
        }
        .sheet(item: $conversationEdit) { edit in
            conversationEditSheet(edit)
        }
        .sheet(item: $imagePreview) { request in
            PhoneConversationImageGallery(request: request)
        }
        .environment(\.openConversationImage, openImage)
        .onChange(of: session.transcriptTarget(for: current, threadID: displayedThreadId)) { _, _ in
            imagePreview = nil
            cancelConversationAction()
        }
        .modifier(CloseWhenGone(isGone: chatIsGone, waiting: showingProfile, close: { closeIfGone() }))
    }

    private func openImage(_ id: ConversationImage.ID) {
        guard let target = session.transcriptTarget(for: current, threadID: displayedThreadId),
              session.conversationImages(in: target).contains(where: { $0.id == id }) else { return }
        imagePreview = PhoneConversationImageGallery.Request(target: target, start: id)
    }

    /// Deleted or archived, here or on another device.  Read from the id the
    /// screen was opened with, because `current` falls back to that snapshot.
    private var chatIsGone: Bool { chat.isGone(in: session.state) }

    private func openDocument(_ message: Message, _ attachment: DocumentFeedbackAttachment) {
        guard let target = session.documentFeedbackTarget(
            for: current, threadID: displayedThreadId, messageID: message.id, attachment: attachment
        ) else {
            session.actionError = "This attachment is no longer available in the current conversation."
            return
        }
        documentFeedback = target
    }

    private struct ConversationEdit: Identifiable {
        let id = UUID()
        let target: Session.ConversationActionTarget
        let messageID: String
        let originalText: String
    }

    private struct ConversationAttempt {
        let target: Session.ConversationActionTarget
        let action: Session.ConversationAction
        let requestID = UUID()
    }

    private func openHostedReply(_ destination: Session.HostedReplyDestination) {
        guard isChatVisible, session.isCurrentHostedReply(destination) else { return }
        hostedReply = destination
    }

    private func openConversationEdit(_ target: Session.ConversationActionTarget, _ message: Message) {
        guard isChatVisible, conversationOperationID == nil,
              session.isCurrentConversationActionTarget(target), let text = message.text else { return }
        conversationEditText = text
        conversationEditError = nil
        conversationEdit = ConversationEdit(target: target, messageID: message.id, originalText: text)
    }

    private func conversationEditSheet(_ edit: ConversationEdit) -> some View {
        let isCurrent = session.isCurrentConversationActionTarget(edit.target)
        let saving = conversationOperationID != nil
        let validText = edit.target.scoped ? ScopedConversationActions.editedText(conversationEditText) != nil
            : !conversationEditText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("This creates a new version and continues from there.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                TextEditor(text: $conversationEditText)
                    .accessibilityLabel("Message")
                    .disabled(saving)
                    .padding(4)
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
                if let error = conversationEditError {
                    Text(error).font(.footnote).foregroundStyle(.red)
                } else if !isCurrent && !saving {
                    Text("The conversation changed.\u{00A0} You can still copy your edit.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else if !validText && !conversationEditText.isEmpty && !saving {
                    Text("Enter a plain-text message without attachments.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
            .navigationTitle("Edit and Retry")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { conversationEdit = nil }
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView().accessibilityLabel("Sending Edit")
                    } else {
                        Button("Send") {
                            let text = conversationEditText.trimmingCharacters(in: .whitespacesAndNewlines)
                            runConversationAction(.edit(messageID: edit.messageID, originalText: edit.originalText, text: text),
                                                  in: edit.target, editID: edit.id)
                        }
                        .disabled(!isCurrent || !validText)
                    }
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func runConversationAction(_ action: Session.ConversationAction, in target: Session.ConversationActionTarget) {
        runConversationAction(action, in: target, editID: nil)
    }

    private func runConversationAction(
        _ action: Session.ConversationAction, in target: Session.ConversationActionTarget, editID: UUID?
    ) {
        guard isChatVisible, conversationOperationID == nil else { return }
        guard session.transcriptTarget(for: current, threadID: displayedThreadId) == target.transcript,
              session.isCurrentConversationActionTarget(target) else {
            if editID != nil {
                conversationEditError = "The conversation changed.\u{00A0} You can still copy your edit."
            } else {
                session.recordActionError(Session.staleConversationAction)
            }
            return
        }
        let attempt: ConversationAttempt
        if let prior = lastConversationAttempt, prior.target == target, prior.action == action {
            attempt = prior
        } else {
            attempt = ConversationAttempt(target: target, action: action)
            lastConversationAttempt = attempt
        }
        let operation = UUID()
        conversationOperationID = operation
        if editID != nil { conversationEditError = nil }
        conversationActionTask = Task {
            defer {
                if conversationOperationID == operation {
                    conversationOperationID = nil
                    conversationActionTask = nil
                }
            }
            do {
                try await session.runConversationAction(action, in: target, requestID: attempt.requestID)
                guard !Task.isCancelled, conversationOperationID == operation else { return }
                if let editID, conversationEdit?.id == editID { conversationEdit = nil }
            } catch {
                guard !session.isCancellation(error), conversationOperationID == operation else { return }
                if let editID, conversationEdit?.id == editID {
                    conversationEditError = error.localizedDescription
                } else if editID == nil {
                    session.recordActionError(error)
                }
            }
        }
    }

    private func cancelConversationAction() {
        conversationActionTask?.cancel()
        conversationActionTask = nil
        conversationOperationID = nil
        lastConversationAttempt = nil
    }

    /// Back to the chat list once the chat is gone.  On iPad the chat is the
    /// detail column's root, with nothing to go back from, so the list lets go
    /// of it instead (ChatListView `selectedChatIsGone`).
    private func closeIfGone() {
        guard chatIsGone, sizeClass != .regular else { return }
        dismiss()
    }

    /// The pin, when it resolves to a loaded text message.  A pin whose
    /// message is gone or not on this page draws nothing, as on the desktop.
    private var pinnedMessage: Message? {
        BotOrganize.pinnedMessage(id: current.pinnedMessageId, in: messages)
    }

    private func pinnedBanner(_ message: Message) -> some View {
        let chat = current
        let onUnpin: (() -> Void)?
        if !viewingOther, !displayingArchive, BotOrganize.canPin(message),
           let target = session.messagePinTarget(for: chat, threadID: displayedThreadId) {
            onUnpin = { Task { await session.pinMessage(nil, replacing: message.id, in: chat, target: target) } }
        } else {
            onUnpin = nil
        }
        return PinnedMessageBanner(
            message: message,
            chatName: current.isBot ? current.name : nil,
            tint: BotPalette.color(current.color),
            onJump: { session.focus(message.id) },
            onUnpin: onUnpin
        )
        .padding(.horizontal, 16)
    }

    /// Split out of `body` so the Swift compiler can type-check the chat
    /// chrome and the transcript independently.  The combined expression
    /// exceeded the type-check budget on CI.
    private var transcriptColumn: some View {
        let target = session.transcriptTarget(for: current, threadID: displayedThreadId)
        let actionControls = target.flatMap(session.conversationActionControls(in:))
        let hostedReplies = target.flatMap(session.hostedReplyControls(in:))
        let transcript = messages
        let links = session.state.replyLinks(forThread: displayedThreadId, visible: transcript)
        let items = groupMessageRuns(transcript)
        let live = liveRow
        let newestSettled = BottomFollow.newestSettledId(in: transcript)
        return ScrollViewReader { proxy in
                ScrollView {
                    // VStack, not LazyVStack — measured, not assumed
                    // (BF-2609). A lazy stack does not know how tall it is
                    // until its rows have been built, so
                    // `.defaultScrollAnchor(.bottom)` anchors against an
                    // estimate and the chat opens somewhere in the middle of
                    // the conversation. Building all of it up front makes the
                    // height exact and the anchor land on the newest message.
                    // At the 50-message default page the eager cost is the
                    // grouping pass plus 50 row bodies (~3x the ~15 rows a
                    // lazy stack would build, and sub-millisecond of
                    // grouping on the bench in StreamingBatchTests'
                    // companion probe); expanded history is reader-paced,
                    // not streamed, so it never pays that cost per token.
                    // Lazy only wins at several hundred held rows, which
                    // today takes many deliberate Load Earlier taps — if
                    // the default page ever grows to that scale, re-measure
                    // before swapping, because the anchor cost above is a
                    // correctness loss, not a performance trade.
                    VStack(alignment: .leading, spacing: 6) {
                        if let target, session.state.hasMore[target.threadID] == true {
                            Button("Load earlier messages") {
                                // keep the reader where they were: after older
                                // messages are prepended, sit back on the row
                                // that used to be at the top
                                let firstMessageId = transcript.first?.id
                                follow.leaveBottom(newestSettledId: newestSettled)
                                prepending = true
                                Task {
                                    defer { prepending = false }
                                    guard await session.loadOlder(in: target),
                                          session.isCurrentTranscript(target),
                                          displayedThreadId == target.threadID else { return }
                                    // Found again in the new rows: the old top
                                    // row may have joined a longer tool run
                                    // from the loaded page, under a new id.
                                    if let firstMessageId,
                                       let row = transcriptRowId(containing: firstMessageId, in: groupMessageRuns(messages)) {
                                        proxy.scrollTo(row, anchor: .top)
                                    }
                                    // Let the prepended rows lay out under the
                                    // bottom anchor before handing it back.
                                    try? await Task.sleep(for: .milliseconds(250))
                                }
                            }
                            .disabled(prepending)
                            .font(.footnote)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                        }

                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            VStack(alignment: .leading, spacing: 6) {
                                // a gap in time is worth marking; a timestamp
                                // on every message is just noise
                                if transcriptRowStartsAStretch(at: index, in: items) {
                                    stretchSeparator(item.date)
                                }
                                switch item {
                                case let .message(message):
                                    originalMessageButton(message, links: links, target: target, proxy: proxy)
                                    MessageRow(
                                        chat: current,
                                        message: message,
                                        endsRun: endsRun(at: index, in: items, live: live),
                                        threadId: displayedThreadId,
                                        readOnly: viewingOther || displayingArchive,
                                        openDocument: openDocument,
                                        conversationActions: actionControls,
                                        onEditConversationMessage: openConversationEdit,
                                        onConversationAction: runConversationAction,
                                        hostedReplies: hostedReplies,
                                        onHostedReply: openHostedReply
                                    )
                                    .id(ReplySourceAnchor(message.id))
                                case let .run(_, runMessages):
                                    if runMessages.allSatisfy(isFoldableActivity) {
                                        ActivityRunView(
                                            chat: current,
                                            messages: runMessages
                                        )
                                    } else {
                                        let rowEndsRun = endsRun(at: index, in: items, live: live)
                                        VStack(alignment: .leading, spacing: 2) {
                                            ForEach(Array(runMessages.enumerated()), id: \.element.id) { msgIndex, message in
                                                originalMessageButton(message, links: links, target: target, proxy: proxy)
                                                MessageRow(
                                                    chat: current,
                                                    message: message,
                                                    startsRun: msgIndex == 0,
                                                    endsRun: msgIndex == runMessages.count - 1 && rowEndsRun,
                                                    threadId: displayedThreadId,
                                                    readOnly: viewingOther || displayingArchive,
                                                    openDocument: openDocument,
                                                    conversationActions: actionControls,
                                                    onEditConversationMessage: openConversationEdit,
                                                    onConversationAction: runConversationAction,
                                                    hostedReplies: hostedReplies,
                                                    onHostedReply: openHostedReply
                                                )
                                                .id(ReplySourceAnchor(message.id))
                                            }
                                        }
                                        .accessibilityElement(children: .contain)
                                        .accessibilityLabel(
                                            messageRunAccessibilityLabel(
                                                item,
                                                sender: runSenderLabel(for: runMessages.first),
                                                relativeTime: runRelativeTimeLabel(for: runMessages.first)
                                            )
                                        )
                                    }
                                }
                            }
                            .id(item.id)
                        }

                        // The reply as it is typed. It sits after the last
                        // settled message and disappears the moment the real
                        // one arrives — the store clears it on the same frame
                        // that appends the message, so there is never a beat
                        // where both are on screen.
                        liveRowView(live, after: items)
                        if case let .bot(bot) = current {
                            ContextNoteBanner(bot: bot, threadId: displayedThreadId, viewingOther: viewingOther)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .bottom) {
                        Color.clear
                            .frame(height: 1)
                            .id(Self.bottomId)
                            .accessibilityHidden(true)
                    }
                    .modifier(LegacyTranscriptProbe(
                        enabled: useLegacyFollow,
                        follow: $follow,
                        tracker: scrollTracker,
                        newestSettledId: newestSettled,
                        repin: { repinToBottom(proxy) }
                    ))
                }
                .accessibilityIdentifier("conversation-transcript")
                // Opaque header: the transcript starts below the tabs and
                // never shows through them.  Glass over the bubbles was
                // what made Monitor's thread leak into the tab strip.
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 0) {
                        chatHeader
                        if displayingArchive {
                            archivedBanner
                        } else if viewingOther {
                            viewingBanner
                        }
                    }
                }
                // A conversation grows from the bottom: a transcript shorter
                // than the screen rests at the bottom, and opening a chat
                // starts on the newest message rather than the oldest.  While
                // the reader is scrolled up, growth leaves them where they
                // are (see TranscriptFollowModifier).
                .modifier(TranscriptFollowModifier(
                    follow: $follow,
                    tracker: scrollTracker,
                    newestSettledId: newestSettled,
                    legacy: useLegacyFollow,
                    prepending: prepending,
                    repin: { repinToBottom(proxy) }
                ))
                .overlay(alignment: .bottom) {
                    jumpToLatest(transcript: transcript, proxy: proxy)
                }
                // Follow a new message, a send, or the live row appearing —
                // only while following, and never animated: a glide on every
                // message is the movement this screen must not make.  Keyed
                // so a pending send's id swap does not count as new.
                .onChange(of: BottomFollow.followKey(for: transcript, live: live)) { _, _ in
                    guard follow.isFollowing else { return }
                    let now = TranscriptScrollTracker.now
                    if scrollTracker.holdsFollow(at: now) || scrollTracker.appScrollUntil > now {
                        // Something else is moving the transcript; follow
                        // once it has finished.
                        followStream(proxy)
                    } else {
                        scrollToBottom(proxy)
                    }
                }
                .onChange(of: bottomScrollRequest) { _, _ in
                    guard follow.isFollowing else { return }
                    scrollToBottom(proxy)
                }
                // Follow the text as it arrives, at most ten times a second
                // and without animation.  Animating every token turns a
                // smooth stream into a stutter, because each scroll
                // interrupts the last.
                .onChange(of: session.state.streaming[displayedThreadId]?.count ?? 0) { _, length in
                    guard length > 0, follow.isFollowing else { return }
                    followStream(proxy)
                }
                // A search hit: go to its row (a folded tool step is reached
                // through its run) and stop following, so the next token does
                // not pull the reader straight back to the bottom.
                .onChange(of: session.focusedMessage(in: target)) { _, messageId in
                    guard let messageId,
                          let row = transcriptRowId(containing: messageId, in: items)
                    else { return }
                    follow.leaveBottom(newestSettledId: newestSettled)
                    withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(row, anchor: .center) }
                    session.consumeFocus(messageId)
                }
                // A viewed thread's first page may not be held yet; the
                // store answers whether a fetch is still needed, so a frame
                // that landed first is never refetched.
                .task(id: target) {
                    if viewingOther, let target { await session.ensureViewedThreadLoaded(in: target) }
                }
                .task(id: displayedThreadId) {
                    if let messageId = session.focusedMessage(in: target),
                       let row = transcriptRowId(containing: messageId, in: items) {
                        follow.leaveBottom(newestSettledId: newestSettled)
                        proxy.scrollTo(row, anchor: .center)
                        session.consumeFocus(messageId)
                        return
                    }
                    follow.resume()
                    scrollToBottom(proxy)
                    try? await Task.sleep(nanoseconds: 60_000_000)
                    if follow.isFollowing {
                        scrollToBottom(proxy)
                    }
                }
                .onAppear {
                    if session.focusedMessage(in: target) == nil {
                        follow.resume()
                        scrollToBottom(proxy)
                    }
                }
            }
            .id(displayedThreadId)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Per-message anchors also reach the middle of a grouped run.
    private struct ReplySourceAnchor: Hashable {
        let bytes: Data
        init(_ id: String) { bytes = Data(id.utf8) }
    }

    @ViewBuilder
    private func originalMessageButton(
        _ message: Message, links: TranscriptReplyLinks, target: Session.TranscriptTarget?, proxy: ScrollViewProxy
    ) -> some View {
        if let link = links.link(for: message) {
            Group {
                if let target {
                    Button {
                        guard !prepending, session.isCurrentTranscript(target),
                              displayedThreadId.utf8.elementsEqual(target.threadID.utf8) else { return }
                        let visible = messages
                        let current = session.state.replyLinks(forThread: target.threadID, visible: visible)
                        guard let row = visible.first(where: { $0.id.utf8.elementsEqual(message.id.utf8) }),
                              let fresh = current.link(for: row), fresh.sourceID.utf8.elementsEqual(link.sourceID.utf8),
                              fresh.excerpt.utf8.elementsEqual(link.excerpt.utf8) else { return }
                        follow.leaveBottom(newestSettledId: BottomFollow.newestSettledId(in: visible))
                        withAnimation(reduceMotion ? nil : .default) {
                            proxy.scrollTo(ReplySourceAnchor(link.sourceID), anchor: .center)
                        }
                    } label: {
                        originalMessageLabel(link)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Open Original Message")
                    .accessibilityValue(Text(verbatim: link.excerpt))
                    .disabled(prepending)
                } else {
                    // Both rows are already visible during a reconnect. Only
                    // the live route can offer navigation to the original.
                    originalMessageLabel(link)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Replying To")
                        .accessibilityValue(Text(verbatim: link.excerpt))
                }
            }
            .frame(maxWidth: .infinity, alignment: message.role == .user ? .trailing : .leading)
            #if DEBUG && targetEnvironment(simulator)
            .onAppear { ChatFixture.recordReplyExcerptIfRequested(message, link: link) }
            #endif
        }
    }

    private func originalMessageLabel(_ link: TranscriptReplyLinks.Link) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: "arrowshape.turn.up.left")
                .foregroundStyle(.tint)
            Text(verbatim: link.excerpt)
                .multilineTextAlignment(.leading)
                .lineLimit(2)
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
        .contentShape(Rectangle())
    }

    /// "Jump to Latest", while the reader is away from the bottom.
    private func jumpToLatest(transcript: [Message], proxy: ScrollViewProxy) -> some View {
        ZStack {
            if !follow.isFollowing {
                JumpToLatestPill(count: follow.unseenCount(in: transcript)) {
                    follow.resume()
                    // Follow scrolls wait for the glide rather than cutting
                    // it short with a jump.
                    if !reduceMotion { scrollTracker.appScrollStarted(duration: 0.45) }
                    withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) {
                        proxy.scrollTo(Self.bottomId, anchor: .bottom)
                    }
                    Haptics.selection()
                }
                .padding(.bottom, 10)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: follow.isFollowing)
    }

    /// Back to the newest message after layout left a following reader
    /// short of it.  Checked again here because the request was queued.
    /// While a reply streams the size anchor does not hold on every token,
    /// so this shares the streaming throttle rather than adding scrolls.
    private func repinToBottom(_ proxy: ScrollViewProxy) {
        guard follow.isFollowing else { return }
        followStream(proxy)
    }

    /// Straight to the end, with no animation.
    private func scrollToBottom(_ proxy: ScrollViewProxy) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(Self.bottomId, anchor: .bottom)
        }
    }

    /// One follow scroll per streaming interval, plus a trailing one so the
    /// last tokens of a burst are not left below the fold.
    ///
    /// Never while a finger, its coast, or an animated scroll is moving the
    /// transcript: the scroll waits, checking again each interval, so it
    /// neither pulls text out from under the reader nor cuts the glide to
    /// the newest message short.  The trailing scroll checks again when it
    /// fires, since a touch can begin after it was queued.
    private func followStream(_ proxy: ScrollViewProxy) {
        let now = TranscriptScrollTracker.now
        let notBefore: Double?
        if scrollTracker.holdsFollow(at: now) {
            notBefore = now + BottomFollow.streamingScrollInterval
        } else if scrollTracker.appScrollUntil > now {
            notBefore = scrollTracker.appScrollUntil
        } else {
            notBefore = nil
        }
        switch StreamingFollowThrottle.decide(
            now: now,
            lastScroll: scrollTracker.lastStreamingScroll,
            trailingScheduled: scrollTracker.trailingScrollScheduled,
            notBefore: notBefore
        ) {
        case .now:
            scrollTracker.lastStreamingScroll = now
            scrollToBottom(proxy)
        case let .after(delay):
            scrollTracker.trailingScrollScheduled = true
            let tracker = scrollTracker
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                tracker.trailingScrollScheduled = false
                guard follow.isFollowing else { return }
                followStream(proxy)
            }
        case .skip:
            break
        }
    }

    private func stretchSeparator(_ date: Date) -> some View {
        Text(RelativeStamp.separator(date))
            .font(.caption.weight(.medium))
            .foregroundStyle(Color.secondary.opacity(0.7))
            .frame(maxWidth: .infinity)
            .padding(.top, 10)
            .padding(.bottom, 4)
    }

    /// The reply being typed, shaped like the row it settles into, or the
    /// typing indicator before any text exists.
    @ViewBuilder
    private func liveRowView(_ live: BottomFollow.LiveRow, after items: [TranscriptItem]) -> some View {
        switch live {
        case .text, .reasoning:
            VStack(alignment: .leading, spacing: 6) {
                // The settled message gets a stretch separator when it
                // follows a long gap; show it now so it is not added on
                // arrival.
                if liveReplyStartsAStretch(after: items, now: Date()) {
                    stretchSeparator(Date())
                }
                LiveReplyRow(
                    chat: current,
                    sender: liveSender,
                    text: live == .text ? session.state.streaming[displayedThreadId] : nil,
                    reasoning: live == .reasoning ? session.state.reasoningWindows[displayedThreadId] : nil
                )
            }
            .id(Self.liveBubbleId)
        case .typing:
            TypingIndicatorView(tintColor: BotPalette.color(current.color))
                .id(Self.liveBubbleId)
                .accessibilityLabel("\(current.name) is working")
        case .none:
            EmptyView()
        }
    }

    // MARK: - Header

    /// Solid chrome: back and identity, plus opaque thread tabs.  The
    /// transcript starts below this block.
    ///
    /// Nothing sits to the right of the identity.  "New task" and "Watch
    /// computer" used to live there as two more 44pt glass buttons, and the
    /// row they shared with the bot's name was so tight that the name
    /// truncated to "BF…" on a phone — you could not read who you were
    /// talking to.  Both actions are in the composer's + sheet with a line
    /// explaining each, so the header keeps the width for the one thing only
    /// it can say: who this is.
    private var chatHeader: some View {
        VStack(spacing: 8) {
            HStack(alignment: .center) {
                if sizeClass != .regular {
                    Button { dismiss() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.scaled(17, weight: .semibold, relativeTo: .body))
                                .accessibilityHidden(true)
                            if unreadElsewhere > 0 {
                                Text("\(unreadElsewhere)")
                                    .font(.footnote.weight(.semibold))
                                    .padding(.horizontal, 7)
                                    .frame(minWidth: 22, minHeight: 22)
                                    .background(Capsule().fill(Color.secondary.opacity(0.22)))
                            }
                        }
                        .foregroundStyle(Color.primary)
                        .padding(.leading, 12)
                        .padding(.trailing, unreadElsewhere > 0 ? 8 : 12)
                        .frame(height: 44)
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .glassCapsule()
                    .accessibilityLabel(unreadElsewhere > 0 ? "Back, \(unreadElsewhere) unread" : "Back")
                    .accessibilityHint("Returns to your chats")
                } else {
                    Color.clear.frame(width: 44, height: 44)
                }

                Spacer(minLength: 4)

                Button(action: openProfile) {
                    HStack(spacing: 8) {
                        ChatAvatarView(
                            chat: current,
                            size: 36,
                            state: BotState.forChat(current, in: session.state),
                            animated: BotState.forChat(current, in: session.state).showsActivity
                        )
                        .providerBadge(for: current, avatarSize: 36)
                        .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                // The name is the one thing in this row that
                                // cannot be replaced by an icon, so it wins the
                                // contested width and truncates last.  The
                                // badge and the connection mark are fixed-size
                                // and yield instead.
                                Text(current.name)
                                    .font(.headline.weight(.semibold))
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(1)
                                    .layoutPriority(1)
                                if headerShowsBypass { BypassBadge() }
                                // A label inside the identity button: the
                                // state reads as part of who you are talking
                                // to, and that button's own accessibility
                                // label already names it, so this one stays
                                // silent itself.
                                headerConnectionMark
                            }
                            if !current.subtitle.isEmpty {
                                Text(current.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(Color.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(headerProfileAccessibilityLabel)

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 16)

            // Background jobs: draws nothing until a bot in this conversation
            // has one worth showing (running, or ended in the last half hour).
            // Follows the viewed thread, like the transcript below it.
            JobsPill(threadId: displayedThreadId, showsBotNames: isRoomChat)

            if case let .bot(bot) = current,
               session.config?.allowsMultipleBotThreads == true {
                ThreadTabBar(bot: bot)
            }

            if let pinned = pinnedMessage {
                pinnedBanner(pinned)
                #if DEBUG && targetEnvironment(simulator)
                    .onAppear { ChatFixture.recordPinnedBannerIfRequested(pinned) }
                #endif
            }
        }
        .padding(.top, 4)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .background(Color(uiColor: .systemBackground), ignoresSafeAreaEdges: .top)
    }

    @ViewBuilder
    private var archivedBanner: some View {
        if case let .bot(bot) = current {
            VStack(spacing: 6) {
                Label("Archived Conversation", systemImage: "archivebox")
                    .font(.subheadline.weight(.semibold))
                HStack {
                    Button("Manage Tasks") { showingTasks = true }
                    if viewingOther {
                        Spacer()
                        Button("Back to Active Thread") { session.showActiveThread(for: bot) }
                    }
                }
                .font(.footnote.weight(.semibold))
                readOnlyTranscriptShareMenu
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(Color.secondary.opacity(0.08))
        }
    }

    /// The read-only banner over a browsed retained thread: which thread is
    /// on screen, where the bot is actually working, and the two ways out.
    /// Switching stays gated on the turn finishing, exactly as tab
    /// switching was; backing out just drops the pin.
    @ViewBuilder
    private var viewingBanner: some View {
        if case let .bot(bot) = current,
           let viewed = viewedThreadId,
           let viewedTask = (bot.tasks ?? []).first(where: { $0.threadId == viewed }) {
            let activeTitle = (bot.tasks ?? []).first(where: { $0.threadId == bot.threadId })?.title
            let loading = session.state.loadingThread[viewed] == true && messages.isEmpty
            VStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "eye")
                        .font(.scaled(12, weight: .semibold, relativeTo: .caption))
                        .foregroundStyle(Color.secondary)
                        .accessibilityHidden(true)
                    Text(
                        "Viewing “\(viewedTask.title.isEmpty ? "Untitled Thread" : viewedTask.title)”\(loading ? " — loading…" : "")"
                    )
                    .font(.scaled(13, relativeTo: .footnote))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(2)
                    Spacer(minLength: 0)
                }
                Text(
                    bot.busy == true
                        ? (viewedThreadSendRoute == .perContext
                            ? "Messages sent here queue on this thread while \(bot.name) works in “\(activeTitle?.isEmpty == false ? activeTitle! : "Untitled Thread")”."
                            : "\(bot.name) is working in “\(activeTitle?.isEmpty == false ? activeTitle! : "Untitled Thread")”.")
                        : "The active thread is “\(activeTitle?.isEmpty == false ? activeTitle! : "Untitled Thread")”. Sending here switches automatically."
                )
                .font(.scaled(12, relativeTo: .caption))
                .foregroundStyle(Color.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 8) {
                    Button("Switch to This Thread") {
                        Task { await session.switchTask(viewedTask, for: bot) }
                    }
                    .buttonStyle(.plain)
                    .font(.scaled(13, weight: .semibold, relativeTo: .footnote))
                    .foregroundStyle(bot.busy == true ? Color.secondary.opacity(0.5) : Color.accentColor)
                    .disabled(bot.busy == true)
                    .accessibilityHint(bot.busy == true ? "Let this turn finish first" : "Make this the active thread")
                    Spacer(minLength: 0)
                    Button("Back to Active Thread") {
                        session.showActiveThread(for: bot)
                    }
                    .buttonStyle(.plain)
                    .font(.scaled(13, weight: .semibold, relativeTo: .footnote))
                    .foregroundStyle(Color.accentColor)
                }
                if viewedThreadSendRoute == .readOnly {
                    readOnlyTranscriptShareMenu
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color.secondary.opacity(0.08))
        }
    }

    @ViewBuilder
    private var readOnlyTranscriptShareMenu: some View {
        let threadID = displayedThreadId
        if let route = session.transcriptExportRoute,
           session.canExportTranscript(threadId: threadID, route: route) {
            Menu {
                Button("Share as Markdown") {
                    shareTranscript(threadID: threadID, format: "markdown", route: route)
                }
                Button("Share as JSON") {
                    shareTranscript(threadID: threadID, format: "json", route: route)
                }
            } label: {
                Label("Share Transcript", systemImage: "square.and.arrow.up")
                    .font(.footnote.weight(.semibold))
            }
            .disabled(transcriptShareTask != nil || shareFile != nil)
        }
    }

    // MARK: - The + sheet

    /// What the composer's + opens: a glass sheet of the things you can do
    /// here, each with a line saying what it does. Rises above the composer;
    /// tapping anywhere else, or the × the + became, puts it away.
    @ViewBuilder
    private var plusSheet: some View {
        if showingPlus {
            ZStack(alignment: .bottom) {
                Color.black.opacity(0.35)
                    .ignoresSafeArea()
                    .onTapGesture { withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) { showingPlus = false } }

                ScrollView(.vertical, showsIndicators: false) {
                    VStack(spacing: 0) {
                        ForEach(plusActions) { action in
                            Button {
                                withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) { showingPlus = false }
                                action.run()
                            } label: {
                                HStack(spacing: 16) {
                                    Image(systemName: action.systemImage)
                                        .font(.scaled(20, weight: .medium, relativeTo: .title3))
                                        .foregroundStyle(action.destructive ? Color.red : Color.primary)
                                        .frame(width: 44, height: 44)
                                        .background(Circle().fill(Color.primary.opacity(0.10)))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(action.title)
                                            .font(.title3.weight(.medium))
                                            .foregroundStyle(action.destructive ? Color.red : Color.primary)
                                        Text(action.subtitle)
                                            .font(.footnote)
                                            .foregroundStyle(Color.secondary)
                                    }
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 18)
                                // A floor, not a lid: the fixed height clipped the
                                // title and subtitle once the text grew.
                                .frame(minHeight: 64)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(action.disabled)
                            .opacity(action.disabled ? 0.45 : 1)
                        }
                    }
                    .padding(.vertical, 10)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(maxHeight: 480)
                .glassSheet(cornerRadius: 30)
                .padding(.leading, 12)
                .padding(.trailing, 44)
                .padding(.bottom, 70)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            .transition(.opacity)
        }
    }

    private struct PlusAction: Identifiable {
        let id: String
        let systemImage: String
        let title: String
        let subtitle: String
        var destructive = false
        var disabled = false
        let run: () -> Void
    }

    /// The rows an Off bot loses.  Only the ones that exist to start a turn:
    /// an Off bot refuses every new turn, so each of these would be a row that
    /// does nothing.  Everything whose liveness does not depend on Off is
    /// absent from this set on purpose and survives the filter below.
    private static let offBotComposingActionIds: Set<String> = [
        "photo", "file", "dictate", "commands", "paste",
        "task", "tasks", "routines", "call",
    ]

    private var plusActions: [PlusAction] {
        var out: [PlusAction] = []

        if session.nativeChatTextOnly != true {
            out.append(PlusAction(
                id: "photo", systemImage: "photo", title: "Photo",
                subtitle: "Attach a photo from your library"
            ) {
                photoPickerGeneration = session.chatDraftRecoveryGeneration
                pickingPhoto = true
            })
            out.append(PlusAction(
                id: "file", systemImage: "doc", title: "File",
                subtitle: "Attach any file from Files"
            ) {
                filePickerDestination = .hosted(session.chatDraftRecoveryGeneration)
                pickingFile = true
            })
        } else if nativeFileDraft == nil, !readingNativeFile, let target = nativeTextFileTarget {
            out.append(PlusAction(
                id: "file", systemImage: "doc", title: "File",
                subtitle: "Attach one UTF-8 text file up to 128 KB"
            ) {
                guard nativeTextFileTarget == target, nativeFileDraft == nil, !readingNativeFile else { return }
                filePickerDestination = .native(target)
                pickingFile = true
            })
        }
        out.append(PlusAction(
            id: "dictate",
            systemImage: dictation.isListening ? "mic.fill" : "mic",
            title: dictation.isListening ? "Stop dictation" : "Dictate",
            subtitle: dictation.isListening ? "Stop listening and keep the text" : "Talk instead of typing",
            disabled: dictation.isStarting || recordingCapabilityTask != nil
        ) {
            toggleComposerRecording()
        })
        out.append(PlusAction(
            id: "commands", systemImage: "command", title: "Slash commands",
            subtitle: "Computer, tasks, and more"
        ) {
            withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.75)) {
                showCommandHUD = true
            }
            draft = ComposerSendRecovery.slashCommandDraft(from: draft)
            composerFocusAfterPlusDismiss = true
        })
        if session.nativeChatTextOnly != true && clipboardHasAttachment {
            out.append(PlusAction(
                id: "paste", systemImage: "doc.on.clipboard", title: "Paste from clipboard",
                subtitle: "Add the copied image or file"
            ) { pasteFromClipboard() })
        }
        if case let .bot(bot) = current {
            if session.config?.allowsMultipleBotThreads == true {
                out.append(PlusAction(
                    id: "task", systemImage: "plus.square.on.square", title: "New task",
                    subtitle: "Start a fresh thread with \(bot.name)", disabled: bot.busy == true
                ) { Task { await session.createTask(for: bot, title: nil) } })
                out.append(PlusAction(
                    id: "tasks", systemImage: "square.stack", title: "Tasks",
                    subtitle: "Switch, rename or remove one"
                ) { showingTasks = true })
                out.append(PlusAction(
                    id: "routines", systemImage: "calendar.badge.clock", title: "Tasks & Routines",
                    subtitle: "Automate tasks on a schedule"
                ) { showingRoutines = true })
            }
            // A voice call talks to the same bot, hands-free.  The call screen
            // owns its lifecycle: appearing starts it, leaving ends it.  It
            // lives here, not in the header, because the header keeps its
            // width for the bot's name.  Outside the Projects gate too: a
            // call is one conversation and needs no thread of its own.
            out.append(PlusAction(
                id: "call", systemImage: "phone.fill", title: "Call \(bot.name)",
                subtitle: "Talk hands-free, out loud"
            ) { showingVoiceCall = true })
            // Deliberately outside the Projects gate.  The header button this
            // action replaces was never gated either, so gating it here would
            // take the only remaining way to watch a bot away from anyone whose
            // Mac runs one conversation per channel.  Kept last so the sheet
            // reads the same as before for everyone who had all four.  A bot
            // that is Off never reaches this list — there it is the whole sheet.
            out.append(PlusAction(
                id: "computer", systemImage: "display", title: "Watch computer",
                subtitle: "Live view of what \(bot.name) is doing"
            ) { showingComputer = true })
        }
        // A channel keeps separate conversations of its own.  A bot-to-bot DM
        // has exactly one, and a workspace on "one conversation per channel"
        // cannot add another, so each control appears only where it can work.
        if case let .room(room) = current, !room.isBotToBot {
            if session.config?.allowsMultipleBotThreads == true {
                out.append(PlusAction(
                    id: "room-task", systemImage: "plus.square.on.square", title: "New task",
                    subtitle: "Start a fresh thread in \(room.name)",
                    disabled: session.state.roomTaskChangesBlocked(room)
                ) { Task { await session.createRoomTask(for: room, title: nil) } })
            }
            if session.config?.allowsMultipleBotThreads == true || (room.tasks?.count ?? 0) > 1 {
                out.append(PlusAction(
                    id: "room-tasks", systemImage: "square.stack", title: "Tasks",
                    subtitle: "Switch, rename or remove one"
                ) { showingTasks = true })
            }
        }
        if let choice = session.homeChatChoice(for: current, threadID: displayedThreadId) {
            out.append(PlusAction(
                id: "home-widget", systemImage: choice.selected ? "rectangle.badge.minus" : "rectangle.badge.plus",
                title: choice.selected ? "Remove From Widget" : "Use for Widget",
                subtitle: choice.selected ? "Clear the Home Screen chat shortcut"
                    : choice.replacesAnotherChat ? "Replace the current Home Screen chat shortcut"
                    : "Open this chat from the Home Screen widget"
            ) { session.toggleHomeChat(choice) })
        }
        let exportTarget = displayedThreadId
        let exportRoute = session.transcriptExportRoute
        let exportUnavailable = exportRoute == nil || transcriptShareTask != nil || shareFile != nil
        out.append(PlusAction(
            id: "share", systemImage: "doc.plaintext", title: "Share Transcript",
            subtitle: "This chat as Markdown", disabled: exportUnavailable
        ) { shareTranscript(threadID: exportTarget, format: "markdown", route: exportRoute) })
        out.append(PlusAction(
            id: "share-json", systemImage: "curlybraces", title: "Share as JSON",
            subtitle: "Structured transcript data", disabled: exportUnavailable
        ) { shareTranscript(threadID: exportTarget, format: "json", route: exportRoute) })
        if current.busy {
            out.append(PlusAction(
                id: "stop", systemImage: "stop.fill", title: "Interrupt",
                subtitle: "Stop the current turn", destructive: true
            ) {
                Task {
                    switch current {
                    case let .bot(bot): await session.interrupt(bot: bot, threadId: displayedThreadId)
                    case let .room(room): await session.interrupt(room: room)
                    }
                }
            })
        }

        // An Off bot refuses every new turn, so the rows above that only exist
        // to start one would each be a row that does nothing.  Off gates
        // STARTING work and never interrupts what is already running
        // (`shared/bot-power.ts`), so the rows whose liveness does not depend
        // on Off are deliberately left in: Interrupt is the only control left
        // that can end a turn — the composer's own Stop sits in the row this
        // state replaces whole — and a transcript can be read and exported
        // from a bot that is Off.  Filtering the built list keeps one
        // definition of each row instead of hand-copying the survivors.
        if case .bot = current, current.isOff {
            return out.filter { !Self.offBotComposingActionIds.contains($0.id) }
        }
        return out
    }

    private func shareTranscript(threadID: String, format: String, route: Session.TranscriptExportRoute?) {
        guard let route, transcriptShareTask == nil, shareFile == nil,
              session.transcriptExportRoute == route, displayedThreadId.utf8.elementsEqual(threadID.utf8) else { return }
        transcriptShareTask = Task {
            defer { transcriptShareTask = nil }
            guard let url = await session.export(threadId: threadID, format: format, route: route) else { return }
            let file = ShareFile(url: url)
            guard !Task.isCancelled, session.transcriptExportRoute == route,
                  displayedThreadId.utf8.elementsEqual(threadID.utf8) else {
                file.remove()
                return
            }
            shareFile = file
        }
    }

    /// Where a run of bubbles gets its tail; `transcriptRowEndsRun` holds
    /// the rule, including the reply being typed counting as the next
    /// message.
    private static let runTimeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    private func endsRun(at index: Int, in items: [TranscriptItem], live: BottomFollow.LiveRow) -> Bool {
        // In a room the settled reply is attributed to the member holding
        // the turn; in a bot chat it carries no speaker.
        let liveSpeaker: String?
        if case .room = current { liveSpeaker = liveSender?.name } else { liveSpeaker = nil }
        return transcriptRowEndsRun(
            at: index,
            in: items,
            liveReply: live == .text || live == .reasoning,
            liveSpeaker: liveSpeaker,
            liveAt: Date()
        )
    }

    private func runSenderLabel(for message: Message?) -> String? {
        guard let message else { return nil }
        if let from = message.from?.name, !from.isEmpty { return from }
        if message.role == .user { return "You" }
        return current.name
    }

    private func runRelativeTimeLabel(for message: Message?) -> String? {
        guard let message else { return nil }
        return Self.runTimeFormatter.localizedString(
            for: Date(timeIntervalSince1970: message.at / 1_000),
            relativeTo: Date()
        )
    }

    private var nativeTextFileTarget: Session.TranscriptTarget? {
        guard isChatVisible, !sending, pendingAttachments.isEmpty,
              !dictation.isListening, !dictation.isStarting, dictation.recordedWAV == nil else { return nil }
        return session.nativeTextFileTarget(for: current, threadID: displayedThreadId)
    }

    private var fileDraftMoved: Bool {
        guard let file = nativeFileDraft else { return false }
        return !session.ownsFileDraft(file.origin, for: current, threadID: displayedThreadId)
    }

    private func sendTarget(for file: NativeFileDraft) -> Session.TranscriptTarget? {
        guard session.ownsFileDraft(file.origin, for: current, threadID: displayedThreadId),
              session.isCurrentSendDestination(file.origin, for: current, threadID: displayedThreadId) else { return nil }
        return nativeTextFileTarget
    }

    private var canSend: Bool {
        guard !displayingArchive, !readingNativeFile else { return false }
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if let nativeFileDraft {
            return !text.isEmpty && sendTarget(for: nativeFileDraft) != nil
        }
        guard pendingAttachments.isEmpty || pendingAttachmentsGeneration == session.chatDraftRecoveryGeneration else {
            return false
        }
        let nativeTurnIsBusy = session.nativeChatTextOnly == true && current.busy && displayedThreadId == current.threadId
        return (!text.isEmpty || !pendingAttachments.isEmpty) && !sending
            && !nativeTurnIsBusy && !(dictation.recordedWAV != nil && current.busy)
    }

    private var hasPendingApproval: Bool {
        messages.contains { $0.card?.isPending == true }
    }

    private var clipboardHasAttachment: Bool {
        let board = UIPasteboard.general
        if board.hasImages { return true }
        if !(board.urls ?? []).isEmpty { return true }
        return board.contains(pasteboardTypes: [
            UTType.pdf.identifier,
            "com.adobe.pdf",
            UTType.fileURL.identifier,
            UTType.data.identifier,
        ])
    }


    /// Returns the task carrying the send, so a caller that has to act on
    /// the server's answer (Steer Now) can wait for it instead of guessing
    /// with a sleep.  Callers that do not care discard it.
    private func busySendDefaultMode() -> String {
        // Mirrors DEFAULT_BUSY_SEND_DEFAULT in shared/busy-send-default.ts
        // (steer by default per Dec 8, 2026 owner ruling; BF-2444).
        BusySendPolicy.resolveMode(configured: session.config?.busySendDefault).rawValue
    }

    @discardableResult
    private func submit(_ explicitText: String? = nil, busyDelivery: String? = nil) -> Task<Bool, Never>? {
        guard !displayingArchive, !readingNativeFile else { return nil }
        // This also cancels an in-flight permission prompt before it can
        // open the microphone after the message has already been sent.
        recordingCapabilityTask?.cancel()
        dictation.stop()
        let text = (explicitText ?? draft).trimmingCharacters(in: .whitespacesAndNewlines)
        let outgoing = pendingAttachments
        let recording: (data: Data, transcript: String)? = dictation.recordedWAV.flatMap { data in
            dictation.recordedTranscript.map { (data: data, transcript: $0) }
        }
        guard !text.isEmpty || !outgoing.isEmpty, !sending else { return nil }
        let nativeFile = nativeFileDraft
        let nativeFileTarget: Session.TranscriptTarget?
        if let nativeFile {
            guard explicitText == nil, busyDelivery == nil, !text.isEmpty,
                  let target = sendTarget(for: nativeFile) else { return nil }
            nativeFileTarget = target
        } else {
            nativeFileTarget = nil
            guard outgoing.isEmpty || pendingAttachmentsGeneration == session.chatDraftRecoveryGeneration else { return nil }
        }
        // The server intentionally refuses recorded sends while a bot is
        // steering; keep the capture locally rather than upload an orphan.
        guard recording == nil || !current.busy else { return nil }
        // A recording is linked to the conversation it was captured in, and
        // the route into another conversation carries text only.
        if recording != nil, viewedThreadId != nil, viewedThreadId != current.threadId {
            // Keep the capture:  it belongs to the conversation it was
            // recorded in, and refusing this send must not destroy it.
            return nil
        }
        session.stopDraftVoice(owner: draftVoiceOwner)
        let routeGeneration = session.chatRouteGeneration
        let targetThread = viewedThreadId
        let targetChat = current
        let targetThreadID = displayedThreadId
        let intoOtherConversation: Bool
        if case .bot = targetChat, let targetThread {
            intoOtherConversation = targetThread != targetChat.threadId
        } else {
            intoOtherConversation = false
        }
        let usesLegacyContent = recording != nil || !outgoing.isEmpty || busyDelivery != nil
        if (usesLegacyContent && session.nativeChatTextOnly != false)
            || (intoOtherConversation && session.nativeChatTextOnly == nil) {
            let capturedDraft = draft
            sending = true
            return Task {
                let allowed = await session.allowsComposerSend(
                    on: routeGeneration, hasAttachments: !outgoing.isEmpty, hasRecording: recording != nil,
                    busyDelivery: busyDelivery, intoOtherConversation: intoOtherConversation
                )
                sending = false
                guard allowed, session.chatRouteGeneration == routeGeneration,
                      displayedThreadId == targetThreadID, current.id == targetChat.id,
                      draft == capturedDraft, pendingAttachments == outgoing,
                      dictation.recordedWAV == recording?.data,
                      dictation.recordedTranscript == recording?.transcript else { return false }
                return await submit(explicitText, busyDelivery: busyDelivery)?.value ?? false
            }
        }
        let recoveryGeneration = session.chatDraftRecoveryGeneration
        draft = ""
        clearPendingAttachments()
        nativeFileDraft = nil
        dictation.discardRecording()
        showCommandHUD = false
        // Sending is the reader asking to be at the newest message again,
        // like Messages: the pending row is followed into view.  The request
        // covers a send that fails before that row exists.
        follow.resume()
        bottomScrollRequest &+= 1
        SoundEffects.playSent()
        Haptics.impact(.medium)
        let threadId = targetThread ?? targetChat.threadId
        let sentText = text
        sending = true
        let explicitDelivery = busyDelivery.flatMap { BusySendMode(rawValue: $0.lowercased()) }
        let isHarnessBot: Bool
        if case .bot = targetChat, session.nativeChatTextOnly == false {
            isHarnessBot = true
        } else {
            isHarnessBot = false
        }
        let resolvedDelivery = isHarnessBot
            ? BusySendPolicy.resolveDelivery(
                explicit: explicitDelivery,
                configured: session.config?.busySendDefault,
                isBusy: targetChat.busy,
                isViewingOtherThread: intoOtherConversation,
                configLoaded: session.config != nil
            )
            : explicitDelivery
        let delivery = resolvedDelivery?.rawValue
        let task = Task {
            let outcome: Session.MessageSendOutcome
            if let nativeFile, let nativeFileTarget {
                outcome = await session.sendNativeTextFile(nativeFile.selection, text: sentText, to: nativeFileTarget)
            } else {
                outcome = await session.send(
                    sentText,
                    to: targetChat,
                    intoConversation: targetThread,
                    attachments: outgoing,
                    recording: recording,
                    busyDelivery: delivery,
                    on: routeGeneration
                )
            }
            sending = false
            if outcome.ok,
               case let .bot(bot) = targetChat,
               BusySendPolicy.shouldInterruptAfterQueuedSend(
                   resolvedDelivery: resolvedDelivery,
                   serverQueued: outcome.queued,
                   isViewingOtherThread: intoOtherConversation
               ),
               session.chatRouteGeneration == routeGeneration,
               displayedThreadId == threadId,
               current.id == targetChat.id {
                await session.interrupt(bot: bot)
            }
            guard !outcome.ok, !outcome.deliveryUnconfirmed, session.chatDraftRecoveryGeneration == recoveryGeneration,
                  displayedThreadId == threadId, current.id == targetChat.id else { return outcome.ok }
            let transcript = session.state.transcript(forThread: threadId)
            guard outcome.clientNonce.isEmpty || ComposerSendRecovery.shouldRestoreClearedDraft(
                sendSucceeded: outcome.ok,
                clientNonce: outcome.clientNonce,
                transcript: transcript
            ) else { return outcome.ok }
            if let nativeFile {
                guard isChatVisible, draft.isEmpty, nativeFileDraft == nil, !readingNativeFile,
                      pendingAttachments.isEmpty, !dictation.isListening, !dictation.isStarting,
                      dictation.recordedWAV == nil,
                      session.ownsFileDraft(nativeFile.origin, for: current, threadID: displayedThreadId),
                      session.isCurrentSendDestination(nativeFile.origin, for: current, threadID: threadId),
                      session.takeRejectedSendDraft(outcome.clientNonce, for: current, threadID: threadId) != nil
                else { return outcome.ok }
                nativeFileDraft = nativeFile
            }
            if draft.isEmpty { draft = sentText }
            if pendingAttachments.isEmpty { replacePendingAttachments(outgoing) }
            if let recording, dictation.recordedWAV == nil {
                dictation.restoreRecording(recording.data, transcript: recording.transcript)
            }
            return outcome.ok
        }
        return task
    }

    private var canRestoreRejectedDraft: Bool {
        isChatVisible && canShowComposerForDisplayedThread && !current.isOff && !sending && draft.isEmpty && pendingAttachments.isEmpty
            && nativeFileDraft == nil && !dictation.isListening && !dictation.isStarting && dictation.recordedWAV == nil
    }

    private func restoreRejectedDraft(_ id: String, focus: Bool = false) {
        guard canRestoreRejectedDraft,
              let unsent = session.takeRejectedSendDraft(id, for: current, threadID: displayedThreadId) else { return }
        draft = unsent.text
        replacePendingAttachments(unsent.attachments)
        if let file = unsent.nativeTextFile, let origin = session.transcriptTarget(for: current, threadID: displayedThreadId) {
            nativeFileDraft = NativeFileDraft(selection: file, origin: origin)
        }
        if let recording = unsent.recording {
            dictation.restoreRecording(recording.data, transcript: recording.transcript)
        }
        if focus { composerFocused = true }
    }

    private func steerSend() {
        // A message sent into a viewed conversation queues there and
        // steers nothing:  the interrupt would land on the bot's active
        // conversation, cancelling a turn the message never joined.
        if let viewed = viewedThreadId, viewed != current.threadId { return }
        let generation = session.chatRouteGeneration
        let threadId = displayedThreadId
        let target = current
        guard let sent = submit(busyDelivery: "steer") else { return }
        if case let .room(room) = target {
            Task {
                guard await sent.value, session.chatRouteGeneration == generation,
                      displayedThreadId == threadId, current.id == target.id, current.busy else { return }
                await session.interrupt(room: room)
            }
        }
    }

    private func steerNow() {
        Task {
            switch current {
            case let .bot(bot): await session.interrupt(bot: bot, threadId: displayedThreadId)
            case let .room(room): await session.interrupt(room: room)
            }
        }
    }

    private func cancelQueuedMessage(_ item: QueuedSend, restoringDraft: Bool = false) {
        guard let target = session.transcriptTarget(for: current, threadID: displayedThreadId) else { return }
        Task {
            let cancelled = await session.cancelQueued(item, in: target, restoringDraft: restoringDraft)
            if cancelled, restoringDraft,
               session.isCurrentSendDestination(target, for: current, threadID: displayedThreadId) {
                restoreRejectedDraft(item.queueId, focus: true)
            }
        }
    }

    // MARK: - Composer

#if DEBUG
    private var composerKeyboardAccessoryAvailable: Bool {
        !ProcessInfo.processInfo.arguments.contains("-no-keyboard-accessory")
    }
#else
    private var composerKeyboardAccessoryAvailable: Bool { true }
#endif

    /// Leading `/` and trailing Hide when `inputAccessoryView` is unavailable.
    private var composerFallbackKeyboardBar: some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.75)) {
                    showCommandHUD = true
                }
                draft = ComposerSendRecovery.slashCommandDraft(from: draft)
            } label: {
                Image(systemName: "command")
                    .font(.scaled(16, weight: .medium, relativeTo: .callout))
                    .foregroundStyle(Color.secondary)
                    .accessibilityHidden(true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.secondary.opacity(0.14)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Slash commands")

            Spacer(minLength: 0)

            Button {
                composerFocused = false
            } label: {
                Label(ComposerInputChrome.hideKeyboardTitle, systemImage: ComposerInputChrome.hideKeyboardSymbolName)
                    .font(.subheadline)
                    .foregroundStyle(Color.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.secondary.opacity(0.14)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(ComposerInputChrome.hideKeyboardTitle)
        }
        .padding(.horizontal, 4)
    }

    private var composerPrompt: String {
        dictation.isListening ? "Listening…" : "Ask \(current.name)"
    }

    /// A round + and a glass pill with dictation and send inside it.
    private var composer: some View {
        VStack(spacing: 6) {
            if draft.unicodeScalars.contains(where: { !CharacterSet.whitespacesAndNewlines.contains($0) }),
               !dictation.isListening, !dictation.isStarting, !sending {
                Button {
                    guard isChatVisible, scenePhase == .active else { return }
                    session.readDraftAloud(draft, owner: draftVoiceOwner)
                } label: {
                    let reading = session.speakingDraftOwner == draftVoiceOwner
                    Label(reading ? "Stop Reading Draft" : "Read Draft Aloud",
                          systemImage: reading ? "stop.fill" : "speaker.wave.2")
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .font(.scaled(12, weight: .medium, relativeTo: .caption))
                .foregroundStyle(Color.accentColor)
            }
            if dictation.recordedWAV != nil {
                HStack(spacing: 8) {
                    Label("Recording saved with this message", systemImage: "waveform")
                    Button("Discard audio") { dictation.discardRecording() }
                }
                .font(.caption)
                .foregroundStyle(Color.secondary)
            }
            if let error = dictation.error {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }

            if showCommandHUD {
                CommandSkillHUDView(
                    text: $draft,
                    isVisible: $showCommandHUD,
                    commands: current.isBot
                        ? CommandSkillHUDView.defaultCommands
                        : CommandSkillHUDView.defaultCommands.filter { $0.id != "computer" && ($0.id != "tasks" || current.isBotToBot) },
                    accentColor: BotPalette.color(current.color)
                ) { command in
                    switch command.id {
                    case "computer":
                        draft = ""
                        showingComputer = true
                    case "tasks":
                        draft = ""
                        showingTasks = true
                    default: submit(command.command)
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let mention = mentionTrigger {
                MentionAutocompleteView(
                    text: $draft,
                    trigger: mention.trigger,
                    query: mention.query,
                    bots: session.state.bots,
                    rooms: session.state.rooms,
                    accentColor: BotPalette.color(current.color)
                ) { selected in
                    let prefix = String(draft.prefix(mention.start))
                    draft = "\(prefix)\(mention.trigger)\(selected.name) "
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if ComposerInputChrome.showsFallbackKeyboardBar(
                composerFocused: composerFocused,
                slashBarVisible: showCommandHUD,
                keyboardAccessoryAvailable: composerKeyboardAccessoryAvailable
            ) {
                composerFallbackKeyboardBar
                    .transition(.opacity)
            } else if draft.isEmpty && !hasPendingApproval && !current.busy {
                PredictiveActionChipsView(accentColor: BotPalette.color(current.color)) { chip in
                    draft = chip.prompt
                    composerFocused = true
                }
                .transition(.opacity)
            }

            let queuedSends = session.state.pendingQueued[current.threadId]?.filter(\.queued) ?? []
            if !queuedSends.isEmpty {
                VStack(spacing: 6) {
                    ForEach(queuedSends, id: \.queueId) { item in
                        HStack(spacing: 8) {
                            Image(systemName: "bubble.left")
                                .font(.scaled(13, weight: .medium, relativeTo: .footnote))
                                .foregroundStyle(Color.secondary)
                                .accessibilityHidden(true)
                            Text(item.text)
                                .font(.footnote)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundStyle(Color.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            // Labeled actions, not bare glyphs: three 28pt icons in a
                            // row were easy to mis-tap, and "Steer" beside "Cancel"
                            // says which one ends the wait.  The order is Steer,
                            // Edit, Cancel — Edit sits in the middle so neither
                            // neighbour reads as its default.  The accessibility
                            // labels stay the ones the screen readers already use.
                            Button {
                                steerNow()
                            } label: {
                                Text("Steer")
                                    .font(.scaled(12, weight: .semibold, relativeTo: .caption))
                                    .foregroundStyle(BubbleColor.mine)
                                    .padding(.horizontal, 10)
                                    .frame(height: 28)
                                    .background(Capsule().strokeBorder(BubbleColor.mine.opacity(0.5), lineWidth: 1))
                                    .contentShape(Capsule())
                                    .fixedSize()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Steer Now")

                            Button {
                                cancelQueuedMessage(item, restoringDraft: true)
                            } label: {
                                Text("Edit")
                                    .font(.scaled(12, weight: .semibold, relativeTo: .caption))
                                    .foregroundStyle(Color.secondary)
                                    .padding(.horizontal, 10)
                                    .frame(height: 28)
                                    .background(Capsule().strokeBorder(Color.secondary.opacity(0.4), lineWidth: 1))
                                    .contentShape(Capsule())
                                    .fixedSize()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Edit Queued Message")

                            Button {
                                cancelQueuedMessage(item)
                            } label: {
                                Text("Cancel")
                                    .font(.scaled(12, weight: .semibold, relativeTo: .caption))
                                    .foregroundStyle(Color.red.opacity(0.85))
                                    .padding(.horizontal, 10)
                                    .frame(height: 28)
                                    .background(Capsule().strokeBorder(Color.red.opacity(0.4), lineWidth: 1))
                                    .contentShape(Capsule())
                                    .fixedSize()
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Cancel Queued Message")
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(Color.secondary.opacity(0.12))
                        )
                    }
                }
                .padding(.horizontal, 4)
            }

            let composerAttachments = pendingAttachments + (fileDraftMoved ? [] : nativeFileDraft.map { [$0.selection] } ?? [])
            if !composerAttachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(composerAttachments) { item in
                            HStack(spacing: 6) {
                                PendingAttachmentGlyph(item: item)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.name)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    Text(ChatAttachments.formatSize(item.size))
                                        .font(.caption2)
                                        .foregroundStyle(Color.secondary)
                                }
                                Button {
                                    if nativeFileDraft?.selection.id == item.id {
                                        nativeFileDraft = nil
                                    } else {
                                        ComposerPendingThumbnailCache.remove(id: item.id)
                                        pendingAttachments.removeAll { $0.id == item.id }
                                    }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(Color.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(item.name)")
                            }
                            .padding(.leading, 8)
                            .padding(.trailing, 8)
                            .padding(.vertical, 6)
                            .frame(minHeight: 44)
                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                        }
                    }
                    .padding(.horizontal, 4)
                }
                .frame(minHeight: 44)
            }

            GlassGroup(spacing: 10) {
                HStack(alignment: .bottom, spacing: 10) {
                    Button {
                        dictation.stop()
                        composerFocused = false
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) { showingPlus.toggle() }
                    } label: {
                        Image(systemName: "plus")
                            .font(.scaled(20, weight: .medium, relativeTo: .title3))
                            .foregroundStyle(showingPlus ? Color(uiColor: .systemBackground) : Color.primary)
                            .accessibilityHidden(true)
                            .rotationEffect(.degrees(showingPlus ? 45 : 0))
                            .frame(width: 44, height: 44)
                            .background(Circle().fill(showingPlus ? Color.primary : Color.clear))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .glassCapsule()
                    .accessibilityLabel(showingPlus ? "Close" : "More Actions")
                    .accessibilityHint(showingPlus ? "Closes actions" : "Opens actions for this chat")

                    ZStack(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text(composerPrompt)
                                .font(.body)
                                .foregroundStyle(Color.secondary)
                                .padding(.leading, 14)
                                .padding(.trailing, 14)
                                .padding(.vertical, 11)
                                .allowsHitTesting(false)
                        }
                        ComposerMultilineField(
                            text: $draft,
                            isFocused: $composerFocused,
                            placeholder: composerPrompt,
                            isEditable: !dictation.isListening && !dictation.isStarting,
                            usesKeyboardAccessory: composerKeyboardAccessoryAvailable,
                            onHideKeyboard: { composerFocused = false }
                        )
                        .frame(minHeight: 44)
                        .onChange(of: draft) { _, value in
#if DEBUG
                            ChatFirstKeystrokeProbe.matching(session: session, threadID: displayedThreadId)?
                                .draftChanged(length: value.utf16.count)
#endif
                            let showsCommands = ComposerInputChrome.showsSlashCommandBar(draft: value)
                            guard showCommandHUD != showsCommands else { return }
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                                showCommandHUD = showsCommands
                            }
                        }
                    }
                    .glassRounded(cornerRadius: 18, interactive: false)

                    // Mic, Stop and Send live outside the text pill.  Inside
                    // it, a draft that grows past a few lines pushed them
                    // toward the edge and a Stop you cannot see is the same
                    // as no Stop at all.
                    HStack(spacing: 0) {
                        composerMicButton
                        if current.busy { composerStopButton }
                        composerSendButton
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .onDrop(of: [.image, .fileURL, .pdf, .data], isTargeted: nil) { providers in
            let generation = session.chatDraftRecoveryGeneration
            guard allowsHostedAttachment(on: generation) else { return false }
            Task { await addDropItems(providers, on: generation) }
            return true
        }
    }

    private func toggleComposerRecording() {
        if dictation.isListening {
            dictation.stop()
        } else if recordingCapabilityTask == nil {
            let generation = session.chatRouteGeneration
            let threadId = displayedThreadId
            let capturedDraft = draft
            recordingCapabilityTask = Task {
                defer { recordingCapabilityTask = nil }
                guard await session.allowsRecordingStart(on: generation),
                      !Task.isCancelled, session.chatRouteGeneration == generation,
                      displayedThreadId == threadId, draft == capturedDraft,
                      scenePhase == .active, !sending else { return }
                session.stopDraftVoice(owner: draftVoiceOwner)
                composerFocused = false
                dictation.toggle(capturing: capturedDraft)
            }
        }
    }

    /// The microphone, always on screen.  It used to appear only once
    /// dictation was already running, which left the only way to start
    /// talking buried two taps deep in the + sheet — a control you had to go
    /// looking for, on the one input where typing is the slower option.
    private var composerMicButton: some View {
        Button {
            toggleComposerRecording()
            Haptics.selection()
        } label: {
            Image(systemName: dictation.isListening ? "mic.fill" : "mic")
                .font(.scaled(16, weight: .semibold, relativeTo: .callout))
                .foregroundStyle(dictation.isListening ? Color.red : Color.secondary)
                .accessibilityHidden(true)
                .frame(width: 34, height: 34)
                .background(
                    Circle().fill(dictation.isListening ? Color.red.opacity(0.18) : Color.clear)
                )
                .contentShape(Circle())
                .symbolEffect(.pulse, isActive: dictation.isListening)
        }
        .buttonStyle(.plain)
        .disabled(dictation.isStarting || recordingCapabilityTask != nil)
        // The glyph is 34pt; the target a thumb lands on is not.  This is the
        // control a person reaches for one-handed while holding the phone.
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityLabel(dictation.isListening ? "Stop dictation" : "Dictate")
        .accessibilityHint(dictation.isListening
                           ? "Stops listening and keeps the words already spoken"
                           : "Speak instead of typing")
    }

    /// Stop, for while the bot holds the turn.  It used to live only in the +
    /// sheet as "Interrupt", so the control that ends a run was further away
    /// than anything else in the composer.  It sits beside Send rather than
    /// replacing it, because sending during a turn is a real action (queue,
    /// or steer) and must not become unreachable.
    private var composerStopButton: some View {
        Button {
            steerNow()
            Haptics.impact(.medium)
        } label: {
            Image(systemName: "stop.fill")
                .font(.scaled(13, weight: .bold, relativeTo: .footnote))
                .foregroundStyle(Color(uiColor: .systemBackground))
                .accessibilityHidden(true)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color(uiColor: .label)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityLabel("Stop This Turn")
        .accessibilityHint("Stops \(current.name)'s current turn")
    }

    /// Where the message goes, said for the person who is about to send it.
    ///
    /// While another conversation of the bot is on screen, the message
    /// belongs to that conversation:  queued there while the bot works, and
    /// the active conversation is moved first when the bot is idle.
    private var sendHint: String {
        if nativeFileDraft != nil {
            return draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "Enter a message to send this file"
                : "Sends your message with the text file"
        }
        guard let viewed = viewedThreadId, viewed != current.threadId else {
            if case .bot = current, current.busy, session.nativeChatTextOnly == false {
                return busySendDefaultMode() == "steer"
                    ? "Steers \(current.name)'s current turn"
                    : "Queues your message while \(current.name) works"
            }
            return "Sends your message"
        }
        if dictation.recordedWAV != nil {
            return "Recordings cannot be sent into another conversation"
        }
        let title = botTaskTitle(viewed)
        let name: String
        if let title, !title.isEmpty {
            name = title
        } else {
            name = "the conversation on screen"
        }
        return session.nativeChatTextOnly == false && !session.supportsDirectConversationSend && current.busy
            ? "Queues your message in \u{201C}\(name)\u{201D} while \(current.name) works"
            : "Sends your message in \u{201C}\(name)\u{201D}"
    }

    /// The name of one of the bot's own conversations.
    private func botTaskTitle(_ threadId: String) -> String? {
        guard case let .bot(bot) = current else { return nil }
        return (bot.tasks ?? []).first(where: { $0.threadId == threadId })?.title
    }

    /// Send.  The long-press menu (Steer Now, Queue) rides along unchanged.
    private var composerSendButton: some View {
        Button { submit() } label: {
            Image(systemName: "arrow.up")
                .font(.scaled(15, weight: .bold, relativeTo: .subheadline))
                .foregroundStyle(canSend ? Color.white : Color.secondary)
                .accessibilityHidden(true)
                .frame(width: 34, height: 34)
                .background(
                    Circle().fill(canSend ? BubbleColor.mineFilled : Color.secondary.opacity(0.18))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!canSend)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .animation(.easeOut(duration: 0.15), value: canSend)
        .contextMenu {
            if canSend, session.nativeChatTextOnly == false {
                if !viewingOther {
                    Button {
                        steerSend()
                    } label: {
                        Label("Steer Now", systemImage: "bolt.fill")
                    }
                }
                Button {
                    submit(busyDelivery: "queue")
                } label: {
                    Label("Queue Message", systemImage: "clock")
                }
            }
        }
        .accessibilityLabel("Send")
        .accessibilityHint(sendHint)
    }

    /// What replaces the composer while the bot is Off (`shared/bot-power.ts`):
    /// the disabled notice and one button, Turn On.  The two-space gap is a
    /// non-breaking space plus a space so the layout cannot collapse it.
    private func offComposer(for bot: Bot) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "power")
                .font(.scaled(15, weight: .semibold, relativeTo: .subheadline))
                .foregroundStyle(Color.secondary)
                .accessibilityHidden(true)
            Text("This bot is off.\u{00A0} Turn it on to chat.")
                .font(.subheadline)
                .foregroundStyle(Color.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            // The composer's + was the only door into the sheet, and this row
            // replaces the composer whole.  "Watch computer" used to sit in
            // the header instead, ungated, so a bot that is Off could still be
            // watched; without this it could not be reached at all.  Drawn
            // small so the notice keeps its line, tapped at 44pt.
            Button {
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.28)) { showingPlus.toggle() }
            } label: {
                Image(systemName: "plus")
                    .font(.scaled(17, weight: .semibold, relativeTo: .body))
                    .foregroundStyle(Color.secondary)
                    .accessibilityHidden(true)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(Color.secondary.opacity(0.14)))
                    .rotationEffect(.degrees(showingPlus ? 45 : 0))
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showingPlus ? "Close" : "More Actions")
            .accessibilityHint(showingPlus ? "Closes actions" : "Opens actions for this chat")

            Button {
                Task { _ = await session.updateProfile(BotProfilePatch(off: false), for: bot) }
            } label: {
                Text("Turn On")
                    .font(.footnote.weight(.semibold))
                    // White on the brand blue is 3.9:1, under WCAG AA, and the
                    // blue does not change with the appearance.  A tinted
                    // capsule keeps the brand colour and lets the semantic
                    // primary colour carry the text, which clears AA in light
                    // and in dark alike.
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(BubbleColor.mine.opacity(0.15)))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Turn on \(bot.name)")
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 52)
        .glassRounded(cornerRadius: 18, interactive: false)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .accessibilityElement(children: .contain)
    }

    private func pasteFromClipboard() {
        let generation = session.chatDraftRecoveryGeneration
        guard allowsHostedAttachment(on: generation) else { return }
        let board = UIPasteboard.general
        if board.hasImages, let image = board.image {
            addUIImage(image, name: "pasted-image.jpg")
            return
        }
        if let urls = board.urls, !urls.isEmpty {
            Task { await addFiles(urls, on: generation) }
            return
        }
        if let data = board.data(forPasteboardType: UTType.pdf.identifier)
            ?? board.data(forPasteboardType: "com.adobe.pdf") {
            enqueue(name: "pasted.pdf", mime: "application/pdf", data: data)
            return
        }
        for item in board.items {
            for (type, value) in item {
                if type.hasPrefix("public.text") || type.hasPrefix("public.utf8-plain-text") {
                    continue
                }
                guard let data = value as? Data, !data.isEmpty else { continue }
                let ut = UTType(type)
                let mime = ChatAttachments.sniffImageMIME(data)
                    ?? ChatAttachments.mime(forExtension: ut?.preferredFilenameExtension ?? "")
                let ext = ut?.preferredFilenameExtension.map { ".\($0)" } ?? ""
                enqueue(name: "pasted-file\(ext)", mime: mime, data: data)
                return
            }
        }
        session.actionError = "The clipboard has no image or file to attach."
    }

    private func addPhoto(_ item: PhotosPickerItem, on generation: Int) async {
        guard allowsHostedAttachment(on: generation) else { return }
        let loaded = try? await item.loadTransferable(type: Data.self)
        guard allowsHostedAttachment(on: generation) else { return }
        guard let data = loaded else {
            session.actionError = "That photo could not be read."
            return
        }
        if let mime = ChatAttachments.sniffImageMIME(data) {
            enqueue(name: suggestedPhotoName(mime: mime), mime: mime, data: data)
            return
        }
        if let image = UIImage(data: data) {
            addUIImage(image, name: "photo.jpg")
            return
        }
        session.actionError = "Choose a PNG, JPEG, GIF, or WebP image."
    }

    private func suggestedPhotoName(mime: String) -> String {
        switch ChatAttachments.normalizeMIME(mime) {
        case "image/png": return "photo.png"
        case "image/gif": return "photo.gif"
        case "image/webp": return "photo.webp"
        default: return "photo.jpg"
        }
    }

    private func addUIImage(_ image: UIImage, name: String) {
        guard let data = image.jpegData(compressionQuality: 0.9) else {
            session.actionError = "That image could not be attached."
            return
        }
        enqueue(name: name, mime: "image/jpeg", data: data)
    }

    private func handleFilePicker(_ result: Result<[URL], Error>) {
        let destination = filePickerDestination
        filePickerDestination = nil
        guard case let .success(urls) = result else { return }
        switch destination {
        case .hosted(let generation):
            Task { await addFiles(urls, on: generation) }
        case .native(let target):
            guard !readingNativeFile, urls.count == 1, let url = urls.first else { return }
            readingNativeFile = true
            Task {
                defer { readingNativeFile = false }
                await addNativeTextFile(url, from: target)
            }
        case nil:
            break
        }
    }

    private func addNativeTextFile(_ url: URL, from target: Session.TranscriptTarget) async {
        guard nativeTextFileTarget == target, nativeFileDraft == nil else { return }
        do {
            let data = try await Task.detached(priority: .userInitiated) {
                try Self.readNativeTextFile(url)
            }.value
            guard nativeTextFileTarget == target, nativeFileDraft == nil else { return }
            let selection = PendingChatAttachment(name: url.lastPathComponent, mime: "text/plain", data: data)
            if data.count > NativePairedTextFile.maxBytes {
                session.actionError = "Choose a text file no larger than 128 KB."
            } else if NativePairedTextFile(selection: selection) == nil {
                session.actionError = "Choose a supported, nonempty UTF-8 text file."
            } else {
                nativeFileDraft = NativeFileDraft(selection: selection, origin: target)
            }
        } catch {
            guard nativeTextFileTarget == target else { return }
            session.actionError = "Could not read \(url.lastPathComponent)."
        }
    }

    nonisolated private static func readNativeTextFile(_ url: URL) throws -> Data {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = NativePairedTextFile.maxBytes + 1
        var data = Data()
        while data.count < limit, let chunk = try file.read(upToCount: limit - data.count), !chunk.isEmpty {
            data.append(chunk)
        }
        return data
    }

    private func allowsHostedAttachment(on generation: Int) -> Bool {
        session.chatDraftRecoveryGeneration == generation && session.nativeChatTextOnly != true && nativeFileDraft == nil
    }

    private func addFiles(_ urls: [URL], on generation: Int) async {
        guard allowsHostedAttachment(on: generation) else { return }
        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            do {
                let data = try Data(contentsOf: url)
                let mime = ChatAttachments.selectedFileMIME(name: url.lastPathComponent, data: data)
                enqueue(name: url.lastPathComponent, mime: mime, data: data)
            } catch {
                session.actionError = "Could not read \(url.lastPathComponent)."
            }
        }
    }

    private func addDropItems(_ providers: [NSItemProvider], on generation: Int) async {
        for provider in providers {
            guard allowsHostedAttachment(on: generation) else { return }
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                if let url = await loadFileURL(from: provider) {
                    await addFiles([url], on: generation)
                }
                continue
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                if let data = try? await loadData(from: provider, type: UTType.image) {
                    guard allowsHostedAttachment(on: generation) else { return }
                    if let mime = ChatAttachments.sniffImageMIME(data) {
                        enqueue(name: "dropped-image", mime: mime, data: data)
                    } else if let image = UIImage(data: data) {
                        addUIImage(image, name: "dropped-image.jpg")
                    }
                }
                continue
            }
            if let data = try? await loadData(from: provider, type: UTType.data) {
                guard allowsHostedAttachment(on: generation) else { return }
                enqueue(name: "dropped-file", mime: "application/octet-stream", data: data)
            }
        }
    }

    private func loadFileURL(from provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                if let url = item as? URL {
                    continuation.resume(returning: url)
                } else if let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) {
                    continuation.resume(returning: url)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private func loadData(from provider: NSItemProvider, type: UTType) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                if let data {
                    continuation.resume(returning: data)
                } else {
                    continuation.resume(throwing: error ?? APIError.transport("That drop could not be read."))
                }
            }
        }
    }

    private func enqueue(name: String, mime: String, data: Data) {
        let generation = session.chatDraftRecoveryGeneration
        if !pendingAttachments.isEmpty, pendingAttachmentsGeneration != generation { clearPendingAttachments() }
        let normalized = ChatAttachments.normalizeMIME(mime)
        let resolved = ChatAttachments.isAllowedMIME(normalized) ? normalized : "application/octet-stream"
        let ceiling = ChatAttachments.maxBytes(forMIME: resolved)
        if data.isEmpty {
            session.actionError = "\(name) is empty."
            return
        }
        if data.count > ceiling {
            session.actionError = "\(name) is larger than \(ceiling / (1_024 * 1_024)) MB."
            return
        }
        if pendingAttachments.count >= 8 {
            session.actionError = "Remove an attachment before adding another."
            return
        }
        // Sidecar GET and the transcript renderer share four display formats.
        // Convert any other decodable image before upload so a successful send
        // cannot leave behind an attachment the phone cannot read back.
        if ChatAttachments.isImageMIME(resolved), !ChatAttachments.isDisplayImageMIME(resolved) {
            guard let image = UIImage(data: data),
                  let jpeg = image.jpegData(compressionQuality: 0.9)
            else {
                session.actionError = "\(name) could not be converted to PNG, JPEG, GIF, or WebP."
                return
            }
            let jpegName = (name as NSString).deletingPathExtension + ".jpg"
            pendingAttachments.append(PendingChatAttachment(name: jpegName, mime: "image/jpeg", data: jpeg))
            pendingAttachmentsGeneration = generation
            return
        }
        pendingAttachments.append(PendingChatAttachment(name: name, mime: resolved, data: data))
        pendingAttachmentsGeneration = generation
    }

    /// Drop decoded thumbs for attachments that leave the strip.
    private func clearPendingAttachments() {
        replacePendingAttachments([])
    }

    private func replacePendingAttachments(_ next: [PendingChatAttachment]) {
        let kept = Set(next.map(\.id))
        for item in pendingAttachments where !kept.contains(item.id) {
            ComposerPendingThumbnailCache.remove(id: item.id)
        }
        ComposerPendingThumbnailCache.pruneTombstones(keeping: kept)
        for item in next {
            ComposerPendingThumbnailCache.reinstate(id: item.id)
        }
        pendingAttachments = next
        pendingAttachmentsGeneration = next.isEmpty ? nil : session.chatDraftRecoveryGeneration
    }
}

/// The mark on a pending attachment.  A photo uses the picture itself.
/// A file, or an image the phone cannot decode, keeps an icon.
private struct PendingAttachmentGlyph: View {
    let item: PendingChatAttachment
    @State private var thumbnail: UIImage?

    var body: some View {
        Group {
            if let image = thumbnail {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .accessibilityHidden(true)
            } else {
                Image(systemName: item.kind == .image ? "photo" : "doc")
                    .font(.scaled(13, weight: .semibold, relativeTo: .footnote))
                    .frame(width: 36, height: 36)
                    .accessibilityHidden(true)
            }
        }
        .task(id: item.id) {
            let requestedId = item.id
            thumbnail = nil
            let scale = UIScreen.main.scale
            guard let thumb = await ComposerPendingThumbnailCache.thumbnail(for: item, screenScale: scale) else {
                return
            }
            guard ComposerThumbnailCachePolicy.shouldApplyThumbnailToRow(
                requestedId: requestedId,
                rowId: item.id,
                isCancelled: Task.isCancelled
            ) else {
                return
            }
            thumbnail = UIImage(cgImage: thumb.cgImage)
        }
    }
}

/// Applies a row label only when the row itself should be a VoiceOver stop.
/// A system instruction keeps the label off so focus lands on the card.
private struct OptionalAccessibilityLabel: ViewModifier {
    let enabled: Bool
    let label: String

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.accessibilityLabel(label)
        } else {
            content
        }
    }
}

private struct PhoneRecordingReviewSheet: View {
    let target: Session.RecordingReviewTarget
    @EnvironmentObject private var session: Session
    @Environment(\.dismiss) private var dismiss
    @State private var draft: PhoneRecordingDraft
    @State private var saving = false
    @State private var unconfirmed = false

    init(target: Session.RecordingReviewTarget) {
        self.target = target
        _draft = State(initialValue: target.draft)
    }

    var body: some View {
        NavigationStack {
            Form {
                if saving { ProgressView("Saving…") }
                Section("Original Transcript") {
                    Text(verbatim: draft.transcript).textSelection(.enabled)
                }
                Section("Correction (Keeps the Original)") {
                    TextEditor(text: $draft.correction).frame(minHeight: 90)
                        .accessibilityLabel("Correction")
                }
                Section("Note") {
                    TextEditor(text: $draft.comment).frame(minHeight: 90)
                        .accessibilityLabel("Note")
                }
                if !draft.withinLimit {
                    Text("Keep the correction and note within 12,000 characters each.")
                        .foregroundStyle(.red)
                }
                if unconfirmed {
                    Text("The host didn’t confirm the save.\u{00A0} Your text is still here.\u{00A0} Check the recording before trying again.")
                        .foregroundStyle(.red)
                }
                Section {
                    Text("Translation is not configured yet.").foregroundStyle(.secondary)
                }
            }
            .disabled(saving)
            .navigationTitle("Recording Review")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        guard !saving, draft.withinLimit, draft.hasChanges else { return }
                        saving = true
                        unconfirmed = false
                        // Only a deliberate tap can send a review, even if the sheet reappears.
                        Task { @MainActor in
                            let confirmed = await session.saveRecordingReview(
                                target, correction: draft.correction, comment: draft.comment
                            )
                            if confirmed {
                                dismiss()
                            } else {
                                unconfirmed = true
                                saving = false
                            }
                        }
                    }
                    .disabled(saving || !draft.hasChanges || !draft.withinLimit)
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }
}

struct MessageRow: View {
    let chat: Chat
    let message: Message
    /// First bubble of a run from the same speaker: the one that shows the speaker header in rooms.
    var startsRun = true
    /// Last bubble of a run from the same side: the one that gets the tail.
    var endsRun = true
    /// The thread on screen, which is the viewed (non-active) thread while
    /// browsing. Every lookup below follows it instead of the chat's active
    /// thread, so a viewed row never reads the wrong one.
    var threadId: String? = nil
    /// A viewed thread renders without its write actions: answers, reactions,
    /// retries, pins and recording reviews all target the thread on screen,
    /// which is not the execution target.
    var readOnly = false
    var openDocument: ((Message, DocumentFeedbackAttachment) -> Void)? = nil
    var conversationActions: Session.ConversationActionControls? = nil
    var onEditConversationMessage: ((Session.ConversationActionTarget, Message) -> Void)? = nil
    var onConversationAction: ((Session.ConversationAction, Session.ConversationActionTarget) -> Void)? = nil
    var hostedReplies: Session.HostedReplyControls? = nil
    var onHostedReply: ((Session.HostedReplyDestination) -> Void)? = nil
    /// The thread every lookup and action in this row uses.
    private var tid: String { threadId ?? chat.threadId }
    @EnvironmentObject private var session: Session
    @AppStorage(ChatTextSize.defaultsKey) private var chatTextSizeRaw: String = ChatTextSize.defaultValue.rawValue
    @Environment(\.legibilityWeight) private var legibilityWeight
    private var fonts: ChatTextFonts { ChatTextFonts(rawValue: chatTextSizeRaw, legibility: legibility) }

    /// The reader's Bold Text setting, as the platform reports it.
    ///
    /// The environment value is optional, and a nil means the platform's
    /// default weight.
    private var legibility: ChatTextLegibilityWeight {
        switch legibilityWeight {
        case .some(.bold): return .increased
        default: return .standard
        }
    }
    @State private var recordingReviewTarget: Session.RecordingReviewTarget?
    @State private var reviewUnavailable = false
    @State private var replyMarkdownDocument: ReplyMarkdownDocument?

    private static let reactionChoices = ["👍", "❤️", "😂", "🎉", "👀"]

    private var pendingDelivery: QueuedSend.Delivery? {
        guard message.role == .user, message.queueId == message.id else { return nil }
        return session.state.pendingQueued[tid]?.first(where: { $0.queueId == message.id })?.delivery
    }

    private var canEditConversationMessage: Bool {
        guard let actions = conversationActions else { return false }
        return actions.target.scoped ? actions.branch?.edit(message.id) != nil : Session.offersLegacyConversationEdit(message)
    }

    private func canShowVersion(_ destination: Message, actions: Session.ConversationActionControls) -> Bool {
        !actions.target.scoped || actions.branch?.canSwitchVersion(from: message.id, to: destination) == true
    }

    /// This message is the chat's pinned one.
    private var isPinned: Bool {
        chat.pinnedMessageId == message.id
    }

    private var senderBot: Bot? {
        if message.role == .user { return nil }
        if let botId = message.from?.botId {
            return session.state.bot(botId)
        }
        if case let .bot(bot) = chat {
            return bot
        }
        return nil
    }

    private var senderModelSelection: ModelSelection? {
        senderBot.flatMap { Self.modelSelection(of: $0, inThread: tid) }
    }

    /// The model a bot is answering with in this thread, for the provider
    /// mark on its avatar.  Shared with the live reply row so the mark is
    /// already there while the reply is typed.
    static func modelSelection(of bot: Bot, inThread threadId: String) -> ModelSelection? {
        BotConversationModelSelection.selection(for: bot, inThread: threadId)
    }

    /// Whether a settled reply from `bot` carries the Read Aloud capsule.
    /// The live reply reserves the same space, so the row does not grow on
    /// arrival; one condition keeps the two from drifting apart.
    static func offersVoice(from bot: Bot?, hasAudio: Bool, config: ConfigStatus?) -> Bool {
        guard let bot else { return false }
        // Read Aloud is offered by this iPhone's voice, not the Mac's.
        let voice = bot.voice(for: .iphone)
        return hasAudio
            || PersonalVoiceContract.isPersonalVoice(voice)
            || config?.canSpeak(agentVoice: voice) == true
    }

    /// An instruction card speaks for itself. A second label on the row would
    /// land first and, for an older webhook stored as something you typed,
    /// would say "You".
    private var usesInstructionCard: Bool {
        guard message.kind == .text else { return false }
        if DelegationMessageView.parse(
            message.text,
            role: message.role,
            fromName: message.from?.name,
            automationSource: message.automationSource
        ) != nil {
            return true
        }
        if message.role == .system { return true }
        if message.role == .user {
            if WebhookMessageView.parse(message.text) != nil { return true }
            if ImessageMessageView.parse(message.text) != nil { return true }
        }
        return false
    }

    /// Who this message reads as coming from, in the reader's own words.  The
    /// avatar says it on screen, but an avatar is a picture, so VoiceOver said
    /// nothing at all about who had spoken.
    private var accessibilitySender: String {
        if message.role == .user { return "You" }
        if message.role == .system {
            let body = message.text ?? ""
            if WebhookMessageView.parse(message.text) != nil { return "Webhook" }
            if ImessageMessageView.parse(message.text) != nil { return "iMessage" }
            if let delegation = DelegationMessageView.parse(
                message.text,
                role: message.role,
                fromName: message.from?.name,
                automationSource: message.automationSource
            ) {
                return delegation.headline
            }
            return Self.automationSourceLabel(message.automationSource, body: body)
        }
        if let from = message.from?.name, !from.isEmpty { return from }
        if let name = senderBot?.name { return name }
        if case let .room(room) = chat { return room.name }
        return "Bot"
    }

    /// "3 minutes ago", from the same formatter the push diagnostics use, so
    /// the row says when it arrived without the reader leaving the transcript
    /// to find out.
    private var accessibilityTime: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(
            for: Date(timeIntervalSince1970: message.at / 1_000),
            relativeTo: Date()
        )
    }

    @ViewBuilder
    private var avatarBadge: some View {
        // A `.system` row is an auto-delivered routine/webhook/resource
        // instruction, not something the bot said — it renders its own
        // ChannelEventCard below and must not borrow the bot's (or room's)
        // avatar, matching the desktop rendering.
        if message.role == .system {
            EmptyView()
        } else if message.role != .user {
            if let bot = senderBot {
                if endsRun {
                    BotAvatarWithProviderBadge(bot: bot, conversationThreadId: tid, size: 28, state: .idle, animated: false)
                } else {
                    Color.clear.frame(width: 28, height: 28)
                }
            } else if case let .room(room) = chat {
                if endsRun {
                    RoomAvatarView(room: room, size: 28, state: .idle, animated: false)
                } else {
                    Color.clear.frame(width: 28, height: 28)
                }
            }
        }
    }

    @ViewBuilder
    private var messageContent: some View {
        VStack(alignment: message.role == .user ? .trailing : .leading, spacing: 6) {
            content

            if let selection = message.dispatchedModel, !usesInstructionCard {
                Text("Dispatched Model · \(selection.model) (\(selection.instanceId))")
                    .font(fonts.transcriptCaption)
                    .foregroundStyle(Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Dispatched Model \(selection.model), Engine Instance \(selection.instanceId)")
            }

            if message.at > 0 || message.replyTiming != nil {
                HStack(spacing: 12) {
                    if message.at > 0 {
                        Text(message.date.formatted(date: .omitted, time: .shortened))
                            .font(.caption2)
                            .foregroundStyle(Color.secondary)
                            .accessibilityHidden(true)
                    }
                    if let timing = message.replyTiming, !usesInstructionCard {
                        ReplyTimingView(timing: timing)
                    }
                }
            }

            if let comm = message.comm {
                if message.automationSource == "delegation" {
                    Label("From @\(comm.withName)", systemImage: "arrow.down.left.bubble")
                        .font(.scaled(12, relativeTo: .caption))
                        .foregroundStyle(Color.secondary)
                } else {
                    Label("Messaged \(comm.withName)", systemImage: "arrow.up.right.bubble")
                        .font(.scaled(12, relativeTo: .caption))
                        .foregroundStyle(Color.secondary)
                }
            }

            // Stay up while `message.queued` is true, even after `bot.busy`
            // flips false.  Gating on busy made the chip vanish in the gap
            // between turn-end and the drain frame (Sentry on #224).
            if pendingDelivery == .unconfirmed {
                Text("Delivery Unconfirmed")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            } else if message.queued == true {
                HStack(spacing: 4) {
                    Image(systemName: "clock")
                    Text("Queued — sends when this turn finishes")
                }
                .font(.caption2)
                .foregroundStyle(Color.secondary)
            } else if message.steered == true {
                Text("Sent mid-turn")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }

            if let recording = message.recording, message.role == .user {
                VStack(alignment: .leading, spacing: 4) {
                    Button {
                        session.playRecording(message, threadId: tid)
                    } label: {
                        Label(session.speakingMessageId == message.id ? "Stop recording" : "Replay recording",
                              systemImage: session.speakingMessageId == message.id ? "stop.fill" : "waveform")
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    Text("Original transcript: \(recording.transcript.isEmpty ? "(no speech recognized)" : recording.transcript)")
                        .font(fonts.transcriptCaption)
                    if let correction = message.recordingReview?.correction, !correction.isEmpty {
                        Text("Correction: \(correction)").font(fonts.transcriptCaption)
                    }
                    if let comment = message.recordingReview?.comment, !comment.isEmpty {
                        Text("Note: \(comment)").font(fonts.transcriptCaption)
                    }
                    // Recording reviews are filed against the thread on
                    // screen, which a viewed thread is not allowed to be.
                    if !readOnly {
                        Button("Correct or add a note") {
                            let target = session.recordingReviewTarget(for: chat, threadID: tid, message: message)
                            reviewUnavailable = target == nil
                            recordingReviewTarget = target
                        }
                        .font(.caption)
                        if reviewUnavailable {
                            Text("Reconnect and open this recording in its current conversation to edit it.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if let translation = message.translation {
                        Text("Translation (\(translation.language)): \(translation.text)").font(fonts.transcriptCaption)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if message.role == .bot, message.kind == .text,
               Self.offersVoice(from: senderBot, hasAudio: message.audio?.isEmpty == false, config: session.config) {
                replyVoiceControls
            }

            // Reactions are writes against the thread on screen, which a
            // viewed thread is not allowed to be. The counts still read;
            // only the tap goes away — fail closed both in the control
            // state and in the action, so a read-only row can never file
            // a toggle against a thread that is not the execution target.
            if let reactions = message.reactions, !reactions.isEmpty {
                HStack(spacing: 6) {
                    ForEach(reactionGroups(reactions), id: \.emoji) { group in
                        Button("\(group.emoji) \(group.count)") {
                            guard !readOnly else { return }
                            Task { await session.react(to: message, in: tid, emoji: group.emoji) }
                        }
                        .font(.scaled(13, relativeTo: .footnote))
                        .buttonStyle(.bordered)
                        .buttonBorderShape(.capsule)
                        .tint(group.mine ? Color.accentColor : Color.secondary)
                        .disabled(readOnly)
                    }
                }
            }

            if !readOnly, let actions = conversationActions, !actions.target.scoped || actions.branch != nil {
                versionControls(actions)
            }
        }
    }

    @ViewBuilder
    private func versionControls(_ actions: Session.ConversationActionControls) -> some View {
        let versions = session.state.versions(of: message, inThread: tid)
        if versions.count > 1, let index = versions.firstIndex(where: { $0.id == message.id }) {
            let previous = index > 0 ? versions[index - 1] : nil
            let next = index + 1 < versions.count ? versions[index + 1] : nil
            HStack(spacing: 8) {
                Button {
                    guard let previous, canShowVersion(previous, actions: actions) else { return }
                    onConversationAction?(.version(sourceID: message.id, destinationID: previous.id), actions.target)
                } label: {
                    Image(systemName: "chevron.left")
                        .accessibilityHidden(true)
                }
                .disabled(previous.map { !canShowVersion($0, actions: actions) } ?? true)
                .accessibilityLabel("Previous Version")
                Text("\(index + 1) of \(versions.count)")
                Button {
                    guard let next, canShowVersion(next, actions: actions) else { return }
                    onConversationAction?(.version(sourceID: message.id, destinationID: next.id), actions.target)
                } label: {
                    Image(systemName: "chevron.right")
                        .accessibilityHidden(true)
                }
                .disabled(next.map { !canShowVersion($0, actions: actions) } ?? true)
                .accessibilityLabel("Next Version")
            }
            .font(.scaled(12, weight: .medium, relativeTo: .caption))
            .foregroundStyle(Color.secondary)
        }
    }

    @ViewBuilder
    private var replyVoiceControls: some View {
        let reading = session.isReadingReply(message.id, threadID: tid)
        if reading {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { replyVoiceButtons(reading: true) }
                VStack(alignment: .leading, spacing: 6) { replyVoiceButtons(reading: true) }
            }
        } else {
            replyVoiceButtons(reading: false)
        }
    }

    @ViewBuilder
    private func replyVoiceButtons(reading: Bool) -> some View {
        let paused = reading && session.voiceReplyPaused
        let label = reading
            ? (paused ? "Resume Voice" : "Pause Voice")
            : (message.audio?.isEmpty == false ? "Replay Voice" : "Read Aloud")
        let icon = reading ? (paused ? "play.fill" : "pause.fill") : "speaker.wave.2"
        Button {
            if reading {
                session.toggleReplyPause(message.id, threadID: tid)
            } else {
                session.playVoice(message, threadId: tid)
            }
        } label: {
            Label(label, systemImage: icon).frame(minHeight: 32)
        }
        .font(.scaled(12, weight: .medium, relativeTo: .caption))
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)

        if reading {
            Button {
                session.stopReplyVoice(message.id, threadID: tid)
            } label: {
                Label("Stop Voice", systemImage: "stop.fill").frame(minHeight: 32)
            }
            .font(.scaled(12, weight: .medium, relativeTo: .caption))
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
        }
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: message.role == .system ? 0 : 8) {
            avatarBadge
            messageContent
        }
        // `.contain`, not `.combine`: the row names itself, then its buttons
        // stay reachable.  Combining would fold the approval card, the
        // reaction chips and the version switcher into one blob of prose and
        // take every one of them out of the reach of VoiceOver.
        .accessibilityElement(children: .contain)
        // A system row is the instruction card. Naming the row as well puts an
        // extra stop in front of that card, and the card is where the
        // instruction itself is spoken.
        .modifier(OptionalAccessibilityLabel(
            enabled: !usesInstructionCard,
            label: "\(accessibilitySender), \(accessibilityTime)"
        ))
        .contextMenu {
            // `at` is epoch milliseconds on the wire, like every other timestamp
            // the harness sends; SwiftUI's time style wants a Date.
            Text(Date(timeIntervalSince1970: message.at / 1_000), style: .time)
            if let text = message.text, !text.isEmpty {
                Button("Copy", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = text
                }
            }
            if ReplyMarkdownDocument.canSave(message) {
                Button("Save as Markdown", systemImage: "square.and.arrow.down", action: saveReplyMarkdown)
            }
            if let onHostedReply, let destination = hostedReplies?.destination(for: message) {
                Button("Reply…", systemImage: "arrowshape.turn.up.left") {
                    onHostedReply(destination)
                }
            }
            // Pins, reactions and retries all write against the thread on
            // screen, which a viewed thread is not allowed to be. Copying
            // and the timestamp stay, because they write nothing.
            if !readOnly && pendingDelivery == nil {
                // One pin per chat, shown above the transcript.  Pinning another
                // message replaces it, as on the desktop.
                if BotOrganize.canPin(message), let target = session.messagePinTarget(for: chat, threadID: tid) {
                    let previousPin = chat.pinnedMessageId
                    Button(isPinned ? "Unpin Message" : "Pin Message", systemImage: isPinned ? "pin.slash" : "pin") {
                        let messageId: String? = previousPin == message.id ? nil : message.id
                        Task { await session.pinMessage(messageId, replacing: previousPin, in: chat, target: target) }
                    }
                }
                Divider()
                ForEach(Self.reactionChoices, id: \.self) { emoji in
                    Button(emoji) { Task { await session.react(to: message, in: tid, emoji: emoji) } }
                }
                if let actions = conversationActions, canEditConversationMessage {
                    Divider()
                    Button("Edit and Retry", systemImage: "pencil") {
                        onEditConversationMessage?(actions.target, message)
                    }
                    .disabled(actions.isOff)
                }
                if let actions = conversationActions, let regenerate = actions.branch?.regenerate,
                   regenerate.anchorID == message.id {
                    Button("Regenerate", systemImage: "arrow.clockwise") {
                        onConversationAction?(.rerun(regenerate), actions.target)
                    }
                    .disabled(actions.isOff)
                }
            }

            if let reqId = message.card?.requestId {
                Divider()
                Button("Copy Request ID", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = reqId
                }
            }
        }
        .accessibilityActions {
            if ReplyMarkdownDocument.canSave(message) {
                Button("Save as Markdown", action: saveReplyMarkdown)
            }
        }
        .replyMarkdownExporter(document: $replyMarkdownDocument)
        .onChange(of: session.chatRouteGeneration) { _, _ in replyMarkdownDocument = nil }
        .sheet(item: $recordingReviewTarget) { target in
            PhoneRecordingReviewSheet(target: target).id(target.id)
        }
    }

    private func saveReplyMarkdown() {
        guard replyMarkdownDocument == nil else { return }
        replyMarkdownDocument = ReplyMarkdownDocument(message: message)
    }

    @ViewBuilder
    private var content: some View {
        switch message.kind {
        case .text:
            if let delegation = DelegationMessageView.parse(message.text, role: message.role, fromName: message.from?.name, automationSource: message.automationSource) {
                ChannelEventCard(
                    headline: delegation.headline,
                    subtitle: delegation.subtitle,
                    payload: delegation.payload,
                    systemImage: "arrow.triangle.branch",
                    accessibilityName: delegation.headline,
                    spokenWhen: accessibilityTime
                )
            } else if message.role == .system {
                if let webhook = WebhookMessageView.parse(message.text) {
                    WebhookEventCard(view: webhook, spokenWhen: accessibilityTime)
                } else if let imessage = ImessageMessageView.parse(message.text) {
                    ImessageEventCard(view: imessage, spokenWhen: accessibilityTime)
                } else {
                    let body = message.text ?? ""
                    // Headline names what actually fired this — accurate per
                    // message.automationSource (falls back to sniffing the
                    // resource marker for rows persisted before that field
                    // existed), not the hardcoded "Scheduled Run" a manual
                    // Run Now or a resource alert would otherwise wear.
                    // Subtitle is the instruction's own first non-blank line.
                    let first = body.split(whereSeparator: \.isNewline).first(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }).map(String.init) ?? ""
                    let headline = Self.automationSourceLabel(message.automationSource, body: body)
                    ChannelEventCard(
                        headline: headline,
                        subtitle: first.isEmpty || first == "Scheduled Run" ? nil : String(first.prefix(80)),
                        payload: body.isEmpty ? nil : body,
                        systemImage: headline == "Resource Alert" ? "gauge.with.dots.needle.67percent" : "clock.arrow.2.circlepath",
                        // The headline names what fired. The card also speaks
                        // the instruction's first line, not a generic badge.
                        accessibilityName: headline,
                        spokenWhen: accessibilityTime
                    )
                }
            } else if message.role == .user, let webhook = WebhookMessageView.parse(message.text) {
                WebhookEventCard(view: webhook, spokenWhen: accessibilityTime)
            } else if message.role == .user, let imessage = ImessageMessageView.parse(message.text) {
                ImessageEventCard(view: imessage, spokenWhen: accessibilityTime)
            } else if message.role == .user, message.command?.name == "compact" {
                let transcript = session.state.visibleTranscript(forThread: tid)
                let index = transcript.firstIndex { $0.id == message.id }
                let settled = index.map { idx in
                    transcript.dropFirst(idx + 1).contains { later in
                        later.role == .bot && later.kind == .text && later.command?.name != "compact"
                    }
                } ?? false
                Text(ContextMeterMath.compactCopy(settled: settled))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            } else {
                TextBubble(message: message, chat: chat, attachmentThreadID: tid, tailed: endsRun, showsSpeaker: startsRun,
                           openDocument: openDocument)
            }
        case .options:
            CardView(chat: chat, message: message, readOnly: readOnly)
        case .activity:
            ActivityChip(tool: message.tool)
            if !readOnly, let actions = conversationActions, let retry = actions.branch?.retry,
               retry.anchorID == message.id {
                Button("Retry", systemImage: "arrow.clockwise") {
                    onConversationAction?(.rerun(retry), actions.target)
                }
                .font(.scaled(12, weight: .medium, relativeTo: .caption))
                .buttonStyle(.bordered)
                .disabled(actions.isOff)
            }
        case .screen:
            ScreenShot(threadId: tid, message: message)
        case .unknown:
            // A message kind from a newer computer. Almost everything the
            // harness sends carries `text`, so showing it is usually the
            // whole message and always better than a gap in the transcript.
            // When there is nothing to show, show nothing — a placeholder
            // saying "unsupported" is a worse gap than the gap.
            if let text = message.text, !text.isEmpty {
                TextBubble(message: message, chat: chat, tailed: endsRun, showsSpeaker: startsRun)
            }
        }
    }

    private func reactionGroups(_ reactions: [Reaction]) -> [(emoji: String, count: Int, mine: Bool)] {
        Dictionary(grouping: reactions, by: \.emoji)
            .map { (emoji: $0.key, count: $0.value.count, mine: $0.value.contains { $0.by == "user" }) }
            .sorted { $0.emoji < $1.emoji }
    }

    /// The headline on a generic (non-webhook, non-iMessage) auto-delivered
    /// instruction card. Mirrors the TypeScript `automationSourceLabel`
    /// (`src/lib/replies.ts`) exactly, including its wording — prefers the
    /// persisted `automationSource`; a row from before that field existed
    /// falls back to sniffing the resource-trigger marker in the stored
    /// text, and otherwise reads as "Scheduled Run" (a real schedule fire,
    /// the only case that label was ever accurate for).
    static func automationSourceLabel(_ source: String?, body: String) -> String {
        switch source {
        case "resource":
            return "Resource Alert"
        case "manual":
            return "Run Now"
        case "webhook":
            return "Webhook"
        case "schedule":
            return "Scheduled Run"
        case "delegation":
            return "Delegated Task"
        default:
            if DelegationMessageView.isDelegation(body, role: .system) {
                return "Delegated Task"
            }
            return body.contains("[UNTRUSTED RESOURCE SAMPLE]") ? "Resource Alert" : "Scheduled Run"
        }
    }
}

private struct ShareFile: Identifiable {
    let url: URL
    var id: String { url.path }

    func remove() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

private struct ActivityShareSheet: UIViewControllerRepresentable {
    let file: ShareFile
    let onComplete: @MainActor () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [file.url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            file.remove()
            Task { @MainActor in onComplete() }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// The bubble fill that carries white.
///
/// White on the brand blue is 3.9:1, under WCAG AA for the body text the
/// user's own bubble carries, so the blue that holds white text is the brand
/// blue deepened a shade.  The hue does not move.
private extension BubbleColor {
    static let mineFilled = BotPalette.color("blue").mixed(with: .black, amount: 0.12)
}

struct TextBubble: View {
    let message: Message
    let chat: Chat
    var attachmentThreadID: String? = nil
    @EnvironmentObject private var attachmentSession: Session
    var tailed = true
    var showsSpeaker = true
    var openDocument: ((Message, DocumentFeedbackAttachment) -> Void)? = nil
    @Environment(\.horizontalSizeClass) private var sizeClass
    @AppStorage(ChatTextSize.defaultsKey) private var chatTextSizeRaw: String = ChatTextSize.defaultValue.rawValue
    @Environment(\.legibilityWeight) private var legibilityWeight
    private var fonts: ChatTextFonts { ChatTextFonts(rawValue: chatTextSizeRaw, legibility: legibility) }

    /// The reader's Bold Text setting, as the platform reports it.
    ///
    /// The environment value is optional, and a nil means the platform's
    /// default weight.
    private var legibility: ChatTextLegibilityWeight {
        switch legibilityWeight {
        case .some(.bold): return .increased
        default: return .standard
        }
    }

    private var parsedDiff: (filename: String, diff: String)? {
        guard message.role != .user, let source = message.text else { return nil }
        let text = source.trimmingCharacters(in: .whitespacesAndNewlines)
        let diff: String
        if text.hasPrefix("```diff"), text.hasSuffix("```") {
            diff = String(text.dropFirst("```diff".count).dropLast(3))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        } else if text.hasPrefix("diff --git ") {
            diff = text
        } else {
            return nil
        }
        let firstLine = diff.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        let filename = firstLine.split(separator: " ").last.map(String.init)?
            .replacingOccurrences(of: "b/", with: "") ?? "Git patch"
        return (filename, diff)
    }

    private var parsedTable: (headers: [String], rows: [[String]])? {
        guard message.role != .user, let source = message.text else { return nil }
        let lines = source.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count >= 3, lines.allSatisfy({ $0.hasPrefix("|") && $0.hasSuffix("|") }) else {
            return nil
        }
        let headers = Self.tableCells(lines[0])
        let separators = Self.tableCells(lines[1])
        guard !headers.isEmpty, separators.count == headers.count,
              separators.allSatisfy(Self.isTableSeparator) else { return nil }
        let rows = lines.dropFirst(2).map(Self.tableCells)
        guard rows.allSatisfy({ $0.count == headers.count }) else { return nil }
        return (headers, rows)
    }

    private static func tableCells(_ line: String) -> [String] {
        var body = line
        if body.first == "|" { body.removeFirst() }
        if body.last == "|" { body.removeLast() }

        var cells: [String] = []
        var cell = ""
        var escaped = false
        for character in body {
            if escaped {
                if character == "|" {
                    cell.append(character)
                } else {
                    cell.append("\\")
                    cell.append(character)
                }
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else {
                cell.append(character)
            }
        }
        if escaped { cell.append("\\") }
        cells.append(cell.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func isTableSeparator(_ cell: String) -> Bool {
        let compact = cell.replacingOccurrences(of: " ", with: "")
        let core = compact.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
        return core.count >= 3 && core.allSatisfy { $0 == "-" }
    }

    var body: some View {
        let mine = message.role == .user && !DelegationMessageView.isDelegation(message.text, role: message.role, automationSource: message.automationSource)
        let customCard = parsedDiff != nil || parsedTable != nil
        // rooms attribute each line to the member who said it
        let speaker = message.from
        // No face beside the bubble: the bot's face is in the header, and in
        // a room the name line says who spoke. The bubble sits at the edge.
        HStack(alignment: .bottom, spacing: 0) {
            if mine { Spacer(minLength: 56) }

            VStack(alignment: .leading, spacing: 4) {
                if showsSpeaker, let speaker, !mine {
                    Text(speaker.name)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(BotPalette.color(speaker.color))
                }
                // Bots get markdown, you do not — the same split the desktop
                // makes. Markdown you did not intend is worse than markdown
                // you did: a message about `**` should show the asterisks.
                if let diff = parsedDiff {
                    GitPRDiffCardView(filename: diff.filename, diffText: diff.diff)
                } else if let table = parsedTable {
                    SQLResultTableView(columns: table.headers, rows: table.rows)
                } else {
                    let split = ChatAttachments.split(message.text ?? "")
                    if mine {
                        if !split.display.isEmpty {
                            Text(split.display)
                                .font(fonts.messageBody)
                                .foregroundStyle(BubbleColor.mineText)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else if !split.display.isEmpty {
                        let toImessage = ImessageMessageView.stripToImessagePrefix(split.display)
                        if toImessage != nil {
                            Text("To iMessage")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                        MarkdownText(source: toImessage ?? split.display)
                            .foregroundStyle(Color.primary)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            // Keep Markdown links independently reachable by
                            // VoiceOver.  MessageRow already supplies the
                            // speaker/time summary for this container.
                            // While this reply is read aloud, its words
                            // follow the voice (Karaoke.swift).  Only this
                            // bubble's blocks observe the per-word paint.
                            .environment(\.messageKaraoke, KaraokeCenter.shared.karaoke(for: message.id))
                    }
                    ForEach(Array(split.images.enumerated()), id: \.offset) { position, path in
                        AttachedImageView(path: path, reference: .init(
                            messageID: message.id, origin: .attachment(position: position, path: path)
                        ))
                    }
                    let documents = !split.files.isEmpty && mine && message.kind == .text
                        && message.queued != true && message.queueId != message.id && openDocument != nil
                        ? DocumentFeedbackAttachment.referenced(in: message.text ?? "") : []
                    ForEach(Array(split.files.enumerated()), id: \.offset) { _, path in
                        let document = documents.first { $0.path.utf8.elementsEqual(path.utf8) }
                        let label = Label(ChatAttachments.attachmentBasename(path), systemImage: document == nil ? "doc" : "doc.text.magnifyingglass")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(mine ? BubbleColor.mineText : Color.secondary)
                        if let openDocument, let document {
                            Button { openDocument(message, document) } label: { label }
                                .buttonStyle(.plain)
                                .accessibilityHint("Opens the attached text document")
                        } else {
                            label
                        }
                        if let attachmentThreadID,
                           let file = ConversationAttachment(threadID: attachmentThreadID, message: message, path: path),
                           let target = attachmentSession.transcriptTarget(for: chat, threadID: attachmentThreadID) {
                            ConversationAttachmentSaveButton(file: file, isCurrent: {
                                attachmentSession.isCurrentConversationAttachment(file, in: target)
                            }) { progress in
                                try await attachmentSession.downloadAttachment(file, in: target, progress: progress)
                            }
                            .id(file)
                            .id(target)
                            .buttonStyle(.bordered)
                            .foregroundStyle(mine ? BubbleColor.mineText : Color.accentColor)
                            .font(.footnote.weight(.semibold))
                        }
                    }
                }
            }
            .padding(.horizontal, customCard ? 0 : 15)
            .padding(.vertical, customCard ? 0 : 11)
            .frame(maxWidth: sizeClass == .regular ? 560 : .infinity, alignment: .leading)
            .background(
                Group {
                    if !customCard {
                        SpeechBubble(tail: tailed ? (mine ? .trailing : .leading) : .none)
                            .fill(mine ? BubbleColor.mineFilled : BubbleColor.theirs)
                    }
                }
            )
            // leave room for the tail below, so the next row does not sit on it
            .padding(.bottom, !customCard && tailed ? SpeechBubble.tailDrop() : 0)

            if !mine { Spacer(minLength: 44) }
        }
    }
}

/// Incoming webhook as a collapsible work card, not a blue user bubble.
/// Auto-delivered instructions are stored as role=system so the model still
/// sees them as the turn prompt.  Older rows used role=user; the card still
/// catches those.  That does not mean a person typed it.
struct WebhookEventCard: View {
    let view: WebhookMessageView
    var spokenWhen: String? = nil

    var body: some View {
        ChannelEventCard(
            headline: view.headline,
            subtitle: view.subtitle,
            payload: view.payload,
            systemImage: "bolt.horizontal.circle.fill",
            accessibilityName: "Webhook",
            spokenWhen: spokenWhen
        )
    }
}

/// Incoming iMessage as the same left-edge work card as a webhook trigger.
struct ImessageEventCard: View {
    let view: ImessageMessageView
    var spokenWhen: String? = nil

    var body: some View {
        ChannelEventCard(
            headline: view.headline,
            subtitle: view.subtitle,
            payload: view.payload,
            systemImage: "message.fill",
            accessibilityName: "iMessage",
            spokenWhen: spokenWhen
        )
    }
}

struct ChannelEventCard: View {
    let headline: String
    let subtitle: String?
    let payload: String?
    let systemImage: String
    let accessibilityName: String
    var spokenWhen: String? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded = false

    var body: some View {
        let isDark = colorScheme == .dark
        let expandable = payload != nil
        let spoken = ChatAccessibility.instructionCardLabel(
            name: accessibilityName,
            headline: headline,
            subtitle: subtitle,
            when: spokenWhen
        )
        VStack(alignment: .leading, spacing: 0) {
            Group {
                if expandable {
                    Button {
                        withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.76)) {
                            isExpanded.toggle()
                        }
                        Haptics.selection()
                    } label: {
                        headerRow
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(spoken)
                    .accessibilityHint(isExpanded ? "Hides the details" : "Shows the details")
                } else {
                    headerRow
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(spoken)
                }
            }

            if isExpanded, let payload {
                Divider()
                    .overlay(Color.primary.opacity(isDark ? 0.12 : 0.08))
                ScrollView {
                    Text(payload)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Color.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(isDark ? Color.white.opacity(0.04) : Color(uiColor: .tertiarySystemBackground))
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(isDark ? Color.white.opacity(0.06) : Color(uiColor: .secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(isDark ? 0.12 : 0.08), lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(isDark ? 0 : 0.04), radius: 0, y: 1)
        .frame(maxWidth: 580, alignment: .leading)
        .padding(.vertical, 2)
    }

    private var headerRow: some View {
        let isDark = colorScheme == .dark
        return HStack(alignment: .center, spacing: 10) {
            ZStack {
                Circle()
                    .fill(Color.secondary.opacity(0.12))
                    .frame(width: 26, height: 26)
                Image(systemName: systemImage)
                    .font(.scaled(12, weight: .semibold, relativeTo: .caption))
                    .foregroundStyle(Color.secondary)
                    .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(headline)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(isDark ? Color.white : Color.primary)
                    .lineLimit(isExpanded ? 4 : 2)
                    .truncationMode(.tail)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: 8)

            if payload != nil {
                HStack(spacing: 4) {
                    Text(isExpanded ? "Collapse" : "Details")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.scaled(10, weight: .bold, relativeTo: .caption2))
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

/// A tool the bot ran. Deliberately quiet — these are the bulk of a busy
/// transcript and they are context, not content.
struct ActivityChip: View {
    let tool: ToolActivity?

    var body: some View {
        if let tool {
            SkillExecutionReceiptView(
                skillName: tool.name,
                status: ToolStepStatus(ok: tool.ok).receiptStatus,
                durationMs: tool.durationMs ?? 0,
                parameters: tool.target ?? "",
                output: tool.detail ?? ""
            )
            .modifier(ChildStepInset(parentItemId: tool.parentItemId))
        }
    }
}

/// A child step is indented from the bot's own steps, with a rule on its
/// left, the same idea as the desktop transcript.  The words on the row
/// stay Done, Running, or Failed.
private struct ChildStepInset: ViewModifier {
    let parentItemId: String?

    func body(content: Content) -> some View {
        content
            .padding(.leading, parentItemId == nil ? 2 : 18)
            .overlay(alignment: .leading) {
                if parentItemId != nil {
                    Capsule()
                        .fill(Color.secondary.opacity(0.45))
                        .frame(width: 2)
                        .padding(.vertical, 10)
                        .accessibilityHidden(true)
                }
            }
    }
}

/// An interactive folded summary card for a run of tool calls.
/// Shows a live summary statement (e.g. "14 tool calls • run_command ×10, view_file, call_mcp_tool")
/// and expands on tap to display the full individual skill execution receipts.
struct ActivityRunView: View {
    let chat: Chat
    let messages: [Message]
    // No colorScheme environment here: this body uses semantic colors
    // throughout, so every appearance is correct without branching on the
    // scheme.  An unused environment property would warn.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isExpanded: Bool = false

    private var hasFailure: Bool {
        messages.contains { $0.tool?.ok == false }
    }

    /// One sentence for the whole header.  The row carries a headline, a
    /// tool-name summary, a state and a disclosure, which VoiceOver read as
    /// four unlabelled fragments with no indication that tapping did anything.
    private var accessibilityText: String {
        let desc = describeActivityRun(messages)
        var parts = [desc.headline, desc.summary]
        if isRunning {
            parts.append("Still running")
        } else if hasFailure {
            parts.append("\(desc.failedCount) failed")
        } else {
            parts.append("Done")
        }
        return parts.joined(separator: ", ")
    }

    private var isRunning: Bool {
        messages.contains { $0.tool?.ok == nil }
    }

    private var tint: Color {
        BotPalette.color(chat.color)
    }

    /// The round badge beside the headline wears the bot's own colour, so a
    /// reader can tell whose run this is at a glance.  A failure overrides it
    /// with red, because a failed step is the one state that matters more
    /// than whose it was.
    private var badgeTint: Color {
        hasFailure ? .red : tint
    }

    var body: some View {
        let desc = describeActivityRun(messages)

        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.76)) {
                    isExpanded.toggle()
                }
                Haptics.selection()
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(badgeTint.opacity(0.18))
                            .frame(width: 26, height: 26)

                        if isRunning {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(badgeTint)
                        } else if hasFailure {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.scaled(12, weight: .bold, relativeTo: .footnote))
                                .foregroundStyle(Color.red)
                        } else {
                            Image(systemName: "wrench.and.screwdriver.fill")
                                .font(.scaled(12, weight: .semibold, relativeTo: .footnote))
                                .foregroundStyle(badgeTint)
                        }
                    }
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(desc.headline)
                                .font(.scaled(15, weight: .semibold, relativeTo: .subheadline))
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)

                            if hasFailure {
                                Text("• \(desc.failedCount) failed")
                                    .font(.scaled(12, weight: .medium, relativeTo: .caption))
                                    .foregroundStyle(Color.red)
                                    .lineLimit(1)
                            } else if !isRunning {
                                Text("• Done")
                                    .font(.scaled(12, weight: .medium, relativeTo: .caption))
                                    .foregroundStyle(Color.green)
                                    .lineLimit(1)
                            }
                        }

                        Text(desc.summary)
                            .font(.scaled(13, relativeTo: .footnote))
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 4)

                    // The word, not only the chevron: a chevron is a shape a
                    // VoiceOver rotor user never reaches and a glance-reader
                    // has to decode.  It stays inside the tap target and is
                    // hidden from VoiceOver, which gets the whole row instead.
                    HStack(spacing: 4) {
                        Text(isExpanded ? "Collapse" : "Details")
                            .font(.scaled(13, weight: .medium, relativeTo: .footnote))
                            .foregroundStyle(tint)

                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.scaled(10, weight: .bold, relativeTo: .caption2))
                            .foregroundStyle(tint)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(tint.opacity(0.12)))
                    .accessibilityHidden(true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .frame(minHeight: 44)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color(uiColor: .secondarySystemBackground).opacity(0.6))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(hasFailure ? Color.red.opacity(0.35) : Color.secondary.opacity(0.18), lineWidth: 1)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(accessibilityText)
            .accessibilityHint("Double tap to \(isExpanded ? "collapse" : "show") each tool call")

            if isExpanded {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(messages) { msg in
                        if let tool = msg.tool {
                            SkillExecutionReceiptView(
                                skillName: tool.name,
                                status: ToolStepStatus(ok: tool.ok).receiptStatus,
                                durationMs: tool.durationMs ?? 0,
                                parameters: tool.target ?? "",
                                output: tool.detail ?? ""
                            )
                            .modifier(ChildStepInset(parentItemId: tool.parentItemId))
                        }
                    }
                }
                .padding(.leading, 6)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.vertical, 2)
        .onAppear {
            if hasFailure {
                isExpanded = true
            }
        }
    }
}

/// An option card. When it still has a request behind it, this is the
/// screen the companion exists for — a bot stopped, and only a person can
/// let it continue.
struct CardView: View {
    let chat: Chat
    let message: Message
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// A viewed thread shows the card without its answers: approving or
    /// answering would file against the thread on screen, which is not the
    /// execution target.
    var readOnly = false
    @EnvironmentObject private var session: Session
    @State private var answeringPermission = false
    @State private var approvingAll = false
    @State private var questionAnswerTask: Task<Void, Never>?

    private var answering: Bool {
        message.card?.isPermission == false ? !canAnswerQuestion : answeringPermission
    }

    /// One definition of "the refusal", shared by the button tint and the
    /// choice above so the two cannot drift apart.
    private static func isRefusal(_ option: String) -> Bool { OptionCard.isRefusal(option) }

    private var tint: Color { BotPalette.color(chat.color) }

    /// How many waiting permission requests "Approve All" would allow, when
    /// this is the card that carries the button.  One card per conversation
    /// carries it — the newest, beside the composer — and only once there are
    /// two or more, as on the desktop.
    private var approveAllCount: Int? {
        guard message.card?.isPending == true, message.card?.isPermission == true else { return nil }
        let offer = ApproveAll.offer(in: session.state.visibleTranscript(forThread: chat.threadId))
        guard let offer, offer.messageId == message.id else { return nil }
        return offer.count
    }

    @ViewBuilder
    private func approveAllButton(count: Int) -> some View {
        Button {
            answeringPermission = true
            approvingAll = true
            Task {
                await session.approveAll(chat: chat)
                approvingAll = false
                answeringPermission = false
            }
        } label: {
            Text(ApproveAll.label(count: count))
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.primary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(RoundedRectangle(cornerRadius: 20).strokeBorder(tint, lineWidth: 1.5))
        }
        .buttonStyle(.plain)
        .disabled(answering || approvingAll)
        .accessibilityHint(ApproveAll.hint)
    }

    private func answer(card: OptionCard, choice: String) {
        guard !readOnly else { return }
        if !card.isPermission {
            guard questionAnswerTask == nil, let target = questionTarget else { return }
            let routeGeneration = session.chatRouteGeneration
            questionAnswerTask = Task {
                defer { questionAnswerTask = nil }
                await session.answerQuestion(choice, chat: chat, target: target, routeGeneration: routeGeneration)
            }
            return
        }
        answeringPermission = true
        Task {
            await session.answer(chat: chat, card: card, choice: choice)
            answeringPermission = false
        }
    }

    private func choiceButtons(for card: OptionCard, singleLine: Bool = false) -> some View {
        ForEach(card.options.indices, id: \.self) { index in
            let option = card.options[index]
            let refusal = Self.isRefusal(option)
            Button {
                answer(card: card, choice: option)
            } label: {
                Text(card.displayChoice(for: option))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(refusal ? Color.primary : BotPalette.contrastingForeground(for: chat.color))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: singleLine, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background {
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(refusal ? Color.secondary.opacity(0.18) : tint)
                    }
            }
            .buttonStyle(.plain)
            .disabled(answering)
        }
    }

    private var questionTarget: Session.QuestionAnswerTarget? {
        session.questionAnswerTarget(for: chat, message: message)
    }

    private var canAnswerQuestion: Bool {
        guard questionAnswerTask == nil, let target = questionTarget else { return false }
        return !session.questionDrafts.hasConflict(for: target) && session.questionDraft(for: target).canSubmit
    }

    private func sendAnswerText(card: OptionCard, target: Session.QuestionAnswerTarget) {
        guard canAnswerQuestion, questionTarget == target else { return }
        let text = session.questionDraft(for: target).text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        answer(card: card, choice: text)
    }

    /// The typed answer under a question's choices.  Shown only while the
    /// card is pending, so it disappears with the buttons once answered.
    @ViewBuilder
    private func answerField(card: OptionCard) -> some View {
        if let target = questionTarget {
            let draft = session.questionDraft(for: target)
            let canSend = canAnswerQuestion && !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            HStack(spacing: 8) {
                TextField("Type an answer", text: Binding(
                    get: { session.questionDraft(for: target).text },
                    set: { session.setQuestionDraft($0, for: target) }
                ))
                    .font(.subheadline)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.secondary.opacity(0.12))
                    )
                    .submitLabel(.send)
                    .onSubmit { sendAnswerText(card: card, target: target) }
                    .disabled(!canAnswerQuestion)

                Button {
                    sendAnswerText(card: card, target: target)
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                        .foregroundStyle(canSend ? tint : Color.secondary.opacity(0.4))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel("Send Answer")
            }
            if session.questionDrafts.hasConflict(for: target) {
                questionUnavailable("This question changed.\u{00A0} Any answer you typed stays with the original question.")
            } else if draft.phase == .unverified {
                questionUnavailable(session.status == .live
                    ? "The computer couldn’t verify this question.\u{00A0} Your answer is still here."
                    : "This computer is offline.\u{00A0} Your answer is still here.")
            } else if draft.phase == .unconfirmed {
                Text(session.status == .live
                    ? "The computer hasn’t confirmed delivery.\u{00A0} Your answer is still here."
                    : "This computer is offline.\u{00A0} Your answer is still here.")
                    .font(.footnote)
                    .foregroundStyle(Color.secondary)
            } else if draft.phase == .closed {
                Text("This question is no longer open.")
                    .font(.footnote)
                    .foregroundStyle(Color.secondary)
            } else if draft.phase == .delivered {
                Text("Answer sent.")
                    .font(.footnote)
                    .foregroundStyle(Color.secondary)
            }
        } else {
            questionUnavailable("Answers are temporarily unavailable while BotFleet verifies this conversation.")
        }
    }

    private func questionUnavailable(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(Color.secondary)
    }

    var body: some View {
        if message.card?.isPermission == false {
            QuestionDraftUpdates(store: session.questionDrafts) { cardBody }
        } else {
            cardBody
        }
    }

    @ViewBuilder
    private var cardBody: some View {
        if let card = message.card {
            VStack(alignment: .leading, spacing: 10) {
                if card.isPending {
                    Label("\(chat.name) is waiting on you", systemImage: "hand.raised.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.primary)
                }
                Text(card.title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if !card.subtitle.isEmpty {
                    Text(card.subtitle)
                        .font(card.isPending ? .body : .subheadline)
                        .foregroundStyle(card.isPending ? Color.primary : Color.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let held = card.held {
                    Label(held, systemImage: "exclamationmark.shield")
                        .font(.scaled(13, relativeTo: .footnote))
                        .foregroundStyle(.orange)
                }

                // Answers file against the thread on screen, so a viewed
                // thread shows the pending card without its buttons.
                if card.isPending, !readOnly {
                    if !card.options.isEmpty {
                        if card.canOfferHorizontalChoices(accessibilityText: dynamicTypeSize.isAccessibilitySize) {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) { choiceButtons(for: card, singleLine: true) }
                                VStack(spacing: 8) { choiceButtons(for: card) }
                            }
                        } else {
                            VStack(spacing: 8) { choiceButtons(for: card) }
                        }
                    }

                    // Questions (no `tool`) can always be answered in your
                    // own words — including when no choices were offered.
                    if !card.isPermission {
                        answerField(card: card)
                    }

                    if let count = approveAllCount {
                        approveAllButton(count: count)
                    }
                } else if let answered = card.answered {
                    Label(answered, systemImage: "checkmark.circle")
                        .font(.scaled(14, relativeTo: .footnote))
                        .foregroundStyle(Color.secondary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(card.isPending ? tint.opacity(0.12) : Color.secondary.opacity(0.13))
            )
            .overlay {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(card.isPending ? tint : .clear, lineWidth: 1.5)
            }
            .onChange(of: session.chatRouteGeneration) { _, _ in questionAnswerTask?.cancel() }
            .onChange(of: questionTarget) { _, _ in questionAnswerTask?.cancel() }
            .onChange(of: readOnly) { _, _ in questionAnswerTask?.cancel() }
            .onDisappear { questionAnswerTask?.cancel() }
        }
    }
}

private struct QuestionDraftUpdates<Content: View>: View {
    @ObservedObject var store: PendingQuestionDraftStore<Session.SendPairing>
    @ViewBuilder var content: () -> Content

    var body: some View { content() }
}

/// A frame of the bot's computer. In the paged shape the pixels are not in
/// the transcript — they are fetched here, once, when the row appears.
/// A transcript image fetched with the pairing token, never as a bare URL.
struct AttachedImageView: View {
    let path: String
    let reference: ConversationImage.ID
    @EnvironmentObject private var session: Session
    @Environment(\.openConversationImage) private var openImage
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Button { openImage?(reference) } label: {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Image Preview")
            } else {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.secondary.opacity(0.13))
                    .frame(height: 140)
                    .overlay { ProgressView() }
            }
        }
        .frame(maxWidth: 280)
        .task {
            guard image == nil, let fetch = ChatAttachments.fetchPath(forDiskPath: path) else { return }
            let data = await session.avatarData(forPath: fetch)
            if let data { image = await decodeImage(data) }
        }
    }
}

struct ScreenShot: View {
    let threadId: String
    let message: Message
    @EnvironmentObject private var session: Session
    @Environment(\.openConversationImage) private var openImage
    @State private var image: UIImage?

    var body: some View {
        Group {
            if let image {
                Button { openImage?(.init(messageID: message.id, origin: .screenshot)) } label: {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Screenshot Preview")
            } else {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.secondary.opacity(0.13))
                    .frame(height: 160)
                    .overlay { ProgressView() }
            }
        }
        .task {
            guard image == nil else { return }
            let data: Data?
            if let inline = message.png, let decoded = Data(base64Encoded: inline) {
                data = decoded
            } else if message.hasImage == true {
                data = await session.image(threadId: threadId, messageId: message.id)
            } else {
                data = nil
            }
            if let data { image = await decodeImage(data) }
        }
    }
}

/// The live reply as a transcript row, shaped like the `MessageRow` it
/// settles into: the 28pt avatar column and 8pt gap, the bubble, and the
/// Read Aloud capsule's space held open underneath.  Any difference is the
/// message jumping on arrival — text rewrapping when the column narrows by
/// 36pt, or the row growing when the capsule appears.
struct LiveReplyRow: View {
    let chat: Chat
    /// The bot typing: the chat's bot, or the room member holding the turn.
    let sender: Bot?
    let text: String?
    let reasoning: ReasoningWindow?
    @EnvironmentObject private var session: Session

    /// The settled reply ends its run, so it shows the sender's face with
    /// the provider mark; a room with no known speaker shows the room's.
    @ViewBuilder
    private var avatar: some View {
        if let sender {
            // Live reply: drive the one-file / TV-Face player with a working face.
            let face: BotState = sender.busy == true ? .working : .speaking
            BotAvatarWithProviderBadge(
                bot: sender,
                conversationThreadId: chat.threadId,
                size: 28,
                state: face,
                animated: true
            )
        } else if case let .room(room) = chat {
            RoomAvatarView(room: room, size: 28, state: .idle, animated: false)
        }
    }

    /// Rooms attribute each reply to the member who said it.
    private var speaker: (name: String, color: String)? {
        guard case .room = chat, let sender else { return nil }
        return (sender.name, sender.color)
    }

    /// Who is typing, for the row's single announcement.  There is no
    /// timestamp to give: the message has not landed yet.
    private var accessibilitySender: String {
        if let name = sender?.name { return name }
        if case let .room(room) = chat { return room.name }
        return "Bot"
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            avatar
            VStack(alignment: .leading, spacing: 6) {
                StreamingBubble(
                    text: text,
                    reasoning: reasoning,
                    color: sender?.color ?? chat.color,
                    speaker: speaker
                )
                if MessageRow.offersVoice(from: sender, hasAudio: false, config: session.config) {
                    // Held open, not shown: the settled reply puts the real
                    // capsule here, and reserving it means the row does not
                    // grow when it does.
                    Button {} label: {
                        Label("Read Aloud", systemImage: "speaker.wave.2")
                    }
                    .font(.scaled(12, weight: .medium, relativeTo: .caption))
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .hidden()
                    .disabled(true)
                    .accessibilityHidden(true)
                }
            }
        }
        // One label, and one that does not change. The streaming subtree is
        // hidden, so nothing here is re-announced as tokens land; the settled
        // reply replaces this row and carries its own label.
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(accessibilitySender) is replying")
    }
}

/// The reply as it is being typed, styled to match the settled bubble it is
/// about to become — the handover should be invisible, and any difference in
/// padding, width or corner radius reads as the message jumping on arrival.
/// The modifiers below mirror `TextBubble` one for one; change them together.
///
/// A caret rather than a spinner: a spinner says "something is happening
/// somewhere", which the reader already knows. A caret at the end of real
/// text says how far along it is.
///
/// The caret does not blink, deliberately. The obvious way to blink it —
/// `withAnimation(.repeatForever) { flag.toggle() }` in `onAppear` — animates
/// the change once and then sits still, and a caret that blinks twice and
/// stops looks more broken than one that never blinks. A correct version
/// animates opacity on a separate view, which needs a device to get right;
/// static is honest until then.
struct StreamingBubble: View {
    let text: String?
    let reasoning: ReasoningWindow?
    var color: String = "blue"
    /// The room member speaking, shown above the text as the settled
    /// bubble will show it.  `nil` in a bot chat.
    var speaker: (name: String, color: String)?
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                if let speaker {
                    Text(speaker.name)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(BotPalette.color(speaker.color))
                }
                if let reasoning, reasoning.totalSteps > 0, text?.isEmpty != false {
                    AgentThoughtChamberView(
                        window: reasoning,
                        botName: "Bot",
                        mascotColor: BotPalette.color(color),
                        isStreaming: true
                    )
                }
                if let text, !text.isEmpty {
                    // Same renderer as the settled bubble, for the same
                    // reason as the padding: a live reply showing `**bold**`
                    // that snaps to bold on arrival is the message jumping,
                    // just in a different dimension. The parser tolerates the
                    // half-finished markdown this is always holding — an
                    // unclosed fence renders as code, an unclosed link as the
                    // characters typed so far.
                    MarkdownText(source: text, caret: true)
                        .foregroundStyle(Color.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        // Hidden while it streams, not combined: this subtree
                        // is rebuilt on every token frame, so VoiceOver would
                        // re-announce the whole reply as it grows and drown out
                        // everything else. The settled bubble that replaces
                        // this row announces the finished text instead, and the
                        // row around it says who is replying.
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 11)
            .frame(maxWidth: sizeClass == .regular ? 560 : .infinity, alignment: .leading)
            .background(SpeechBubble(tail: .leading).fill(BubbleColor.theirs))
            .padding(.bottom, SpeechBubble.tailDrop())
            Spacer(minLength: 44)
        }
        // No `.textSelection` on purpose: selecting text that is still growing
        // fights the reader, and the settled bubble a frame later is
        // selectable anyway.
    }
}
