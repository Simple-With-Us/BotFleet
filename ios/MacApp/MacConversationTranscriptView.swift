import AppKit
import CompanionCore
import Observation
import SwiftUI

struct MacConversationTranscriptView: View {
    let target: MacSession.ComposerTarget
    @Binding var inputText: String
    let onReadDocument: (MacSession.DocumentFeedbackTarget) -> Void
    @EnvironmentObject private var session: MacSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrollTracking = TranscriptScrollTracking()
    @State private var messageToRestore: String?
    @State private var imagePreview: MacConversationImageGallery.Request?
    @State private var retrying = false
    @State private var loadingVersion: String?
    @State private var loadingPin: Task<Void, Never>?
    @State private var pinContext: PinContext?
    @State private var pinLoadFailed = false
    @State private var replyRequest: ReplyRequest?

    private enum ReplyTarget {
        case hosted(HostedMessageReply)
        case native(NativeMessageReply)
    }

    private struct ReplyRequest: Identifiable {
        let id = UUID()
        let composer: MacSession.ComposerTarget
        let reply: ReplyTarget
    }

    private struct PinContext: Identifiable {
        let pin: MacMessagePinAnchor
        let messages: [Message]
        var id: MacMessagePinAnchor { pin }
    }

    private var threadId: String { target.threadId }
    private var reasoning: String? { session.state.reasoning[threadId] }
    private var streaming: String? { session.state.streaming[threadId] }
    private var messagePin: MacMessagePinAnchor? { session.messagePinAnchor(for: target) }
    private var isRoom: Bool {
        if case .room = target.destination { return true }
        return false
    }
    private var canStartConversation: Bool {
        session.canSubmitMessage && session.viewedThreadSendRoute != .readOnly
            && (!session.isViewingOtherThread || session.isViewingNativeThread || session.viewedThreadSendRoute != nil)
    }

    var body: some View {
        let candidates = session.nativePinCandidateRequest(for: target)
        transcript
            .task(id: candidates) {
                if let candidates { await session.loadNativePinCandidates(candidates) }
            }
            .sheet(item: $imagePreview) { request in
                MacConversationImageGallery(request: request)
            }
            .sheet(item: $replyRequest) { request in
                switch request.reply {
                case .hosted(let reply):
                    HostedReplySheet(target: reply) { text, requestID in
                        try await session.sendHostedReply(text, to: reply, in: request.composer, requestID: requestID)
                    }
                case .native(let reply):
                    HostedReplySheet(preview: reply.preview) { text, requestID in
                        try await session.sendNativeReply(text, to: reply, in: request.composer, requestID: requestID)
                    }
                }
            }
            .sheet(item: $pinContext) { context in
                if messagePin == context.pin {
                    VStack(spacing: 0) {
                        HStack {
                            Spacer()
                            Button("Back to Conversation") { pinContext = nil }
                                .keyboardShortcut(.cancelAction)
                        }
                        .padding(10)
                        Divider()
                        MacConversationMatchContext(
                            messages: context.messages, matchId: context.pin.messageID, highlightsPin: true
                        )
                    }
                    .frame(minWidth: 420, idealWidth: 600, minHeight: 300, idealHeight: 420)
                }
            }
            .onChange(of: messagePin) { _, _ in clearPinContext() }
            .onDisappear(perform: clearPinContext)
            .alert("Couldn’t Load Pinned Message", isPresented: $pinLoadFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(isRoom
                     ? "The pinned message is unavailable in this Room’s history."
                     : "The pinned message is unavailable in this conversation.")
            }
            .onChange(of: session.composerTarget) { _, _ in imagePreview = nil }
            .onChange(of: session.status.isConnected) { _, connected in
                if !connected { imagePreview = nil }
            }
    }

    @ViewBuilder private var transcript: some View {
        let projection = session.state.macConversationProjection(for: threadId)
        let messages = projection.visible
        if let leaf = projection.missingActiveLeaf {
            VStack(spacing: 8) {
                Label("Selected Version Is Unavailable", systemImage: "point.3.connected.trianglepath.dotted")
                Button("Load Version") {
                    Task { await loadVersion(leaf) }
                }
                .disabled(!session.status.isConnected || loadingVersion == leaf)
                historyControl(oldest: projection.all.first?.id, newest: nil)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: leaf) { await loadVersion(leaf) }
        } else if messages.isEmpty, reasoning?.isEmpty != false, streaming?.isEmpty != false {
            emptyState
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .safeAreaInset(edge: .top, spacing: 0) {
                    if let messagePin { pinnedMessageBanner(messagePin, message: nil) }
                }
        } else {
            let items = groupActivityRuns(messages)
            let replyTarget = makeReplyLookup()
            let messageIndices = Dictionary(
                messages.enumerated().map { ($1.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            // The sibling versions of the whole transcript, indexed once for
            // this render rather than rescanned for every row.
            let versionGroups = MacVersionGroups(transcript: projection.supportsVersions ? projection.all : [])
            let replyLinks = session.state.replyLinks(forThread: threadId, visible: messages)
            let oldest = messages.first?.id
            let newest = BottomFollow.newestSettledId(in: messages)
            GeometryReader { available in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 14) {
                            historyControl(oldest: oldest, newest: newest)
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                VStack(spacing: 12) {
                                    if transcriptRowStartsAStretch(at: index, in: items) {
                                        Text(item.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.secondary)
                                            .padding(.vertical, 4)
                                    }
                                    transcriptRow(
                                        item,
                                        replyTarget: replyTarget,
                                        messageIndices: messageIndices,
                                        projection: projection,
                                        versionGroups: versionGroups,
                                        replyLinks: replyLinks
                                    ) { replyID, link in
                                        openOriginalMessage(for: replyID, link: link, in: items, proxy: proxy)
                                    }
                                }
                                .id(TranscriptAnchor.message(item.id))
                            }
                            liveContent
                            Color.clear
                                .frame(height: 1)
                                .padding(.bottom, 16)
                                .accessibilityHidden(true)
                                .id(TranscriptAnchor.latest)
                        }
                        .frame(maxWidth: 760)
                        .padding(.horizontal, 22)
                        .padding(.top, 16)
                        .frame(maxWidth: .infinity)
                        .background {
                            GeometryReader { content in
                                let bounds = content.frame(in: .named(TranscriptScrollSpace.viewport))
                                Color.clear.preference(
                                    key: TranscriptViewportKey.self,
                                    value: TranscriptViewport(
                                        top: bounds.minY, contentHeight: bounds.height, viewportHeight: available.size.height
                                    )
                                )
                            }
                        }
                        .background(alignment: .topLeading) {
                            if #unavailable(macOS 15.0) {
                                MacTranscriptLiveScroll { driver in
                                    updateLegacyScrollPhase(driver, newest: newest, proxy: proxy)
                                }
                                .frame(width: 0, height: 0)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                            }
                        }
                    }
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if let messagePin {
                            pinnedMessageBanner(messagePin, message: session.visiblePinnedMessage(messagePin, in: messages)) { message in
                                cancelPendingFollow()
                                scrollTracking.historyRestore = nil
                                scrollTracking.follow.leaveBottom(newestSettledId: newest)
                                return restoreScroll(to: message.id, in: items, proxy: proxy)
                            }
                        }
                    }
                    .coordinateSpace(name: TranscriptScrollSpace.viewport)
                    .modifier(MacTranscriptScrollAnchors { driver, settled in
                        updateScrollPhase(driver, settled: settled, newest: newest, proxy: proxy)
                    })
                    .onPreferenceChange(TranscriptViewportKey.self) { viewport in
                        updateViewport(viewport, oldest: oldest, newest: newest, proxy: proxy)
                    }
                    .task {
                        // A bottom anchor can reapply when the lazy stack grows.
                        // Open at the latest message using the normal follow path.
                        await Task.yield()
                        if !Task.isCancelled { scheduleFollow(proxy) }
                    }
                    .onChange(of: messageToRestore) { _, messageId in
                        guard let messageId else { return }
                        restoreScroll(to: messageId, in: items, proxy: proxy)
                        messageToRestore = nil
                    }
                    .onDisappear {
                        if #unavailable(macOS 15.0) {
                            updateScrollPhase(.system, settled: nil, newest: newest, proxy: proxy)
                        } else {
                            cancelPendingFollow()
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        MacTranscriptLatestButton(tracking: scrollTracking) {
                            cancelPendingFollow()
                            scrollTracking.historyRestore = nil
                            messageToRestore = nil
                            scrollTracking.follow.resume()
                            scrollToLatest(proxy, animated: true, newest: newest)
                        }
                    }
                }
            }
        }
    }

    private func pinnedMessageBanner(
        _ pin: MacMessagePinAnchor, message: Message?, jump: ((Message) -> Bool)? = nil
    ) -> some View {
        let excerpt = message.map {
            ChatAttachments.split($0.text ?? "").display.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        } ?? ""
        let action = message.flatMap { session.messagePinTarget(for: $0, in: pin.target) }
        return HStack(spacing: 10) {
            Button {
                guard messagePin == pin else { return }
                let visible = session.state.macConversationProjection(for: pin.target.threadId).visible
                if let loaded = session.visiblePinnedMessage(pin, in: visible), jump?(loaded) == true { return }
                openPinContext(pin)
            } label: {
                Label(excerpt.isEmpty ? "Pinned Message" : excerpt, systemImage: "pin.fill")
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .disabled(loadingPin != nil)
            .help("Show the pinned message")
            .accessibilityHint(isRoom
                               ? "Shows this message in the Room’s conversation history"
                               : "Shows this message in the conversation history")
            if loadingPin != nil {
                ProgressView().controlSize(.small).accessibilityLabel("Loading Pinned Message")
            }
            Spacer(minLength: 0)
            if let action, action.clearsPin {
                Button {
                    Task { await session.applyMessagePin(action) }
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Unpin Message")
                .help("Unpin Message")
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 8)
        .background(.bar)
    }

    @discardableResult
    private func restoreScroll(to messageID: String, in items: [TranscriptItem], proxy: ScrollViewProxy) -> Bool {
        guard let row = transcriptRowId(containing: messageID, in: items) else { return false }
        // A restoration establishes a new scroll baseline.
        scrollTracking.viewport = nil
        withoutScrollAnimation { proxy.scrollTo(TranscriptAnchor.message(row), anchor: .top) }
        return true
    }

    private func openOriginalMessage(
        for replyID: String, link: TranscriptReplyLinks.Link, in items: [TranscriptItem], proxy: ScrollViewProxy
    ) {
        guard session.composerTarget == target else { return }
        let visible = session.state.macConversationProjection(for: threadId).visible
        let replyLinks = session.state.replyLinks(forThread: threadId, visible: visible)
        guard let currentReply = visible.first(where: { $0.id.utf8.elementsEqual(replyID.utf8) }),
              let currentLink = replyLinks.link(for: currentReply),
              currentLink.sourceID.utf8.elementsEqual(link.sourceID.utf8),
              currentLink.excerpt.utf8.elementsEqual(link.excerpt.utf8) else { return }

        cancelPendingFollow()
        scrollTracking.historyRestore = nil
        messageToRestore = nil
        scrollTracking.follow.leaveBottom(newestSettledId: BottomFollow.newestSettledId(in: visible))
        restoreScroll(to: currentLink.sourceID, in: items, proxy: proxy)
    }

    private func openPinContext(_ pin: MacMessagePinAnchor) {
        guard messagePin == pin, loadingPin == nil else { return }
        loadingPin = Task { @MainActor in
            defer { if !Task.isCancelled { loadingPin = nil } }
            do {
                let messages = try await session.loadMessagePinContext(pin)
                guard !Task.isCancelled, messagePin == pin else { return }
                pinContext = PinContext(pin: pin, messages: messages)
            } catch {
                if !Task.isCancelled, messagePin == pin { pinLoadFailed = true }
            }
        }
    }

    private func clearPinContext() {
        loadingPin?.cancel()
        loadingPin = nil
        pinContext = nil
        pinLoadFailed = false
    }

    private func loadVersion(_ leaf: String) async {
        guard loadingVersion != leaf else { return }
        loadingVersion = leaf
        defer { if loadingVersion == leaf { loadingVersion = nil } }
        do {
            try await session.loadMissingConversationVersion(leaf, target: target)
            if session.composerTarget == target, !Task.isCancelled { session.conversationActionErrorMessage = nil }
        } catch {
            guard session.composerTarget == target, loadingVersion == leaf, !Task.isCancelled else { return }
            session.conversationActionErrorMessage = error.localizedDescription
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if session.state.loadingThread[threadId] == true {
            ProgressView("Loading Conversation…")
        } else if session.viewedThreadPageIsMissing {
            ContentUnavailableView("Conversation Unavailable", systemImage: "exclamationmark.bubble")
        } else {
            ContentUnavailableView {
                Label("No Messages Yet", systemImage: "bubble.left")
            } description: {
                if canStartConversation { Text("Send a message to start the conversation.") }
            }
        }
    }

    @ViewBuilder
    private func historyControl(oldest: String?, newest: String?) -> some View {
        if session.state.hasMore[threadId] == true {
            VStack(spacing: 6) {
                if let error = session.olderTranscriptErrors[threadId] {
                    Text(error)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if session.loadingOlderTranscripts.contains(threadId) {
                    ProgressView("Loading Earlier Messages…")
                        .controlSize(.small)
                } else {
                    Button("Load Earlier Messages", systemImage: "arrow.up") {
                        guard session.composerTarget == target,
                              let oldest, scrollTracking.historyRestore == nil,
                              !session.loadingOlderTranscripts.contains(threadId) else { return }
                        let pending = TranscriptHistoryRestore(messageId: oldest, top: scrollTracking.viewport?.top)
                        scrollTracking.historyRestore = pending
                        scrollTracking.follow.leaveBottom(newestSettledId: newest)
                        cancelPendingFollow()
                        let leaf = session.conversationBot(forThread: threadId)?.activeLeafId
                        Task {
                            let anchor = await session.loadOlderTranscript(for: target)
                            guard scrollTracking.historyRestore?.id == pending.id else { return }
                            scrollTracking.historyRestore = nil
                            if anchor != nil, session.composerTarget == target,
                               session.conversationBot(forThread: threadId)?.activeLeafId == leaf {
                                messageToRestore = oldest
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .disabled(!session.status.isConnected)
                    .help(session.status.isConnected
                          ? "Load the previous page of this conversation"
                          : "Reconnect to load earlier messages")
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var liveContent: some View {
        if let bot = session.activeBot, session.activeRoom == nil, !session.isViewingOtherThread {
            MacContextNoteBanner(bot: bot, threadId: bot.threadId)
        }
        if let reasoning, !reasoning.isEmpty {
            MacReasoningChamberView(reasoning: reasoning)
        }
        if let streaming, !streaming.isEmpty {
            MacStreamingBubbleView(
                botName: session.activeTitle,
                renderedBlocks: session.transcriptEngine.updateStreamingText(
                    streaming, messageId: "streaming:\(threadId)"
                )
            )
        }
    }

    @ViewBuilder
    private func transcriptRow(
        _ item: TranscriptItem,
        replyTarget: @escaping (Message) -> ReplyTarget?,
        messageIndices: [String: Int],
        projection: MacConversationProjection,
        versionGroups: MacVersionGroups,
        replyLinks: TranscriptReplyLinks,
        openOriginal: @escaping (String, TranscriptReplyLinks.Link) -> Void
    ) -> some View {
        switch item {
        case .run(_, let messages):
            MacTranscriptActivityRunView(messages: messages)
        case .message(let message) where message.kind == .activity:
            let context = session.conversationContext(for: message, threadId: threadId, projection: projection)
            VStack(alignment: .leading, spacing: 4) {
                MacTranscriptActivityView(message: message)
                if context.canRetry {
                    Button(MacConversationAction.retryTurn.title) {
                        guard !retrying else { return }
                        retrying = true
                        Task {
                            await session.performConversationAction(.retryTurn, context: context, target: target)
                            retrying = false
                        }
                    }
                    .font(.caption)
                    .help(MacConversationAction.retryTurn.help)
                    .disabled(retrying)
                }
            }
        case .message(let message) where message.kind == .screen:
            MacTranscriptScreenshotView(message: message, target: target) {
                openImage(.init(messageID: message.id, origin: .screenshot))
            }
        case .message(let message):
            // A message that carried files says so in its text,  so the
            // window splits the files out and draws them beside the words.
            let split = ChatAttachments.split(message.text ?? "")
            let context = session.conversationContext(
                for: message, threadId: threadId, projection: projection, versionGroups: versionGroups
            )
            let bubble = MacMessageBubbleView(
                message: message,
                target: target,
                senderName: message.from?.name ?? session.activeTitle,
                speakerName: message.from?.name ?? session.activeTitle,
                renderedBlocks: session.transcriptEngine.renderedBlocks(for: message, text: split.display),
                compactSettled: messageIndices[message.id].map {
                    MacContextFill.compactSettled(message, in: projection.visible, at: $0)
                } ?? false,
                onQuoteInReply: { text in
                    inputText = MacTranscriptContextMenuBuilder.applyQuoteInReply(text, to: inputText)
                },
                displayText: split.display,
                attachedImages: split.images,
                attachedFiles: split.files,
                onPreviewImage: { position, path in
                    openImage(.init(messageID: message.id, origin: .attachment(position: position, path: path)))
                },
                readableDocuments: split.files.compactMap {
                    session.documentFeedbackTarget(message: message, threadID: threadId, path: $0)
                },
                onReadDocument: onReadDocument,
                actionContext: context,
                onConversationAction: { action in
                    Task { await session.performConversationAction(action, context: context, target: target) }
                },
                makeReplyAction: {
                    replyTarget(message).map { reply in { openReply(reply) } }
                }
            )
            let isUser = message.role == .user
            VStack(alignment: isUser ? .trailing : .leading, spacing: 5) {
                if let link = replyLinks.link(for: message) {
                    replyPreview(link) { openOriginal(message.id, link) }
                        .padding(.leading, isUser ? 36 : 35)
                        .padding(.trailing, isUser ? 0 : 36)
                }
                bubble
            }
        }
    }

    private func makeReplyLookup() -> (Message) -> ReplyTarget? {
        if let index = session.nativeReplyIndex(for: target) {
            return { index.target(for: $0).map(ReplyTarget.native) }
        }
        if let index = session.hostedReplyIndex(for: target) {
            return { index.target(for: $0).map(ReplyTarget.hosted) }
        }
        return { _ in nil }
    }

    private func openReply(_ reply: ReplyTarget) {
        switch reply {
        case .hosted(let targetReply):
            guard session.isCurrentHostedReply(targetReply, in: target) else { return }
        case .native(let targetReply):
            guard session.isCurrentNativeReply(targetReply, in: target) else { return }
        }
        replyRequest = ReplyRequest(composer: target, reply: reply)
    }

    private func replyPreview(_ link: TranscriptReplyLinks.Link, open: @escaping () -> Void) -> some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Image(systemName: "arrowshape.turn.up.left")
                    .accessibilityHidden(true)
                Text(verbatim: link.excerpt)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Open Original Message")
        .accessibilityValue(Text(verbatim: link.excerpt))
        .help("Open Original Message")
    }

    private func openImage(_ id: ConversationImage.ID) {
        guard session.conversationImages(for: target).contains(where: { $0.id == id }) else { return }
        imagePreview = MacConversationImageGallery.Request(target: target, start: id)
    }

    private var isRestoringHistory: Bool {
        scrollTracking.historyRestore != nil || messageToRestore != nil
    }

    private func updateViewport(_ next: TranscriptViewport?, oldest: String?, newest: String?, proxy: ScrollViewProxy) {
        guard let next else { return }
        let previous = scrollTracking.viewport
        scrollTracking.viewport = next
        if let restoring = scrollTracking.historyRestore, let origin = restoring.top,
           oldest == restoring.messageId, abs(next.top - origin) > 40 {
            // Leave a later scroll where the reader put it.  Small layout
            // shifts, such as swapping the load button for progress, are fine.
            scrollTracking.historyRestore = nil
        }
        guard !isRestoringHistory else { return }

        let sample = next.sample
        let scrolledOnly = previous.map { next.onlyScrolled(from: $0) } ?? false
        if scrolledOnly, let previous, sample.offset < previous.sample.offset, scrollTracking.driver == .system {
            scrollTracking.upwardStart = scrollTracking.upwardStart ?? previous.sample
        } else {
            scrollTracking.upwardStart = nil
        }
        let from = scrollTracking.upwardStart ?? previous?.sample
        let driver = scrollTracking.motion.classify(
            scrollTracking.driver, scrolledOnly: scrolledOnly, at: ProcessInfo.processInfo.systemUptime,
            from: from, to: sample
        )
        var nextFollow = scrollTracking.follow
        // A layout shift can leave a paused reader near the bottom.  Only a
        // real scroll back down or a transcript that fits resumes following.
        if nextFollow.isFollowing || !sample.isScrollable || scrolledOnly || driver == .finger || driver == .momentum {
            nextFollow.observe(
                from: from, to: sample, driver: driver,
                gestureNewestOffset: scrollTracking.motion.gestureNewestOffset,
                newestSettledId: newest
            )
        }
        if nextFollow != scrollTracking.follow { scrollTracking.follow = nextFollow }
        if !nextFollow.isFollowing { cancelPendingFollow() }
        if nextFollow.shouldRepin(at: sample, driver: driver) {
            scheduleFollow(proxy)
        }
    }

    private func updateScrollPhase(
        _ driver: TranscriptScrollDriver, settled: TranscriptScrollSample?, newest: String?, proxy: ScrollViewProxy
    ) {
        let previous = scrollTracking.driver
        scrollTracking.driver = driver
        if driver == .finger && previous != .finger {
            scrollTracking.motion.scrollEnded()
            scrollTracking.upwardStart = nil
        }
        if driver == .animation && previous != .animation {
            scrollTracking.unaskedAnimation = ProcessInfo.processInfo.systemUptime >= scrollTracking.appJumpUntil
        }
        guard let settled else {
            cancelPendingFollow()
            return
        }
        scrollTracking.motion.scrollEnded()
        scrollTracking.upwardStart = nil
        let unasked = previous == .animation && scrollTracking.unaskedAnimation
        scrollTracking.unaskedAnimation = false
        scrollTracking.appJumpUntil = 0
        guard !isRestoringHistory else { return }
        var nextFollow = scrollTracking.follow
        if unasked {
            nextFollow.unaskedScrollEnded(at: settled, newestSettledId: newest)
        }
        nextFollow.settled(at: settled)
        if nextFollow != scrollTracking.follow { scrollTracking.follow = nextFollow }
        if nextFollow.shouldRepin(at: settled, driver: .system) { scheduleFollow(proxy) }
    }

    private func updateLegacyScrollPhase(_ driver: TranscriptScrollDriver, newest: String?, proxy: ScrollViewProxy) {
        if driver == .system {
            // A delayed wheel settlement cannot end a newer Jump to Latest.
            guard scrollTracking.driver == .finger || scrollTracking.driver == .momentum else { return }
            updateScrollPhase(.system, settled: scrollTracking.viewport?.sample, newest: newest, proxy: proxy)
        } else if driver != scrollTracking.driver {
            updateScrollPhase(driver, settled: nil, newest: newest, proxy: proxy)
        }
    }

    private func scheduleFollow(_ proxy: ScrollViewProxy) {
        guard scrollTracking.follow.isFollowing, !isRestoringHistory, scrollTracking.driver == .system else { return }
        let delay: Double
        switch StreamingFollowThrottle.decide(
            now: ProcessInfo.processInfo.systemUptime, lastScroll: scrollTracking.lastFollow,
            trailingScheduled: scrollTracking.pendingFollow != nil
        ) {
        case .now: delay = 0
        case .after(let time): delay = time
        case .skip: return
        }
        guard scrollTracking.pendingFollow == nil else { return }
        scrollTracking.pendingFollow = Task { @MainActor in
            if delay > 0 {
                try? await Task.sleep(for: .seconds(delay))
            } else {
                await Task.yield()
            }
            guard !Task.isCancelled else { return }
            scrollTracking.pendingFollow = nil
            guard !isRestoringHistory, let sample = scrollTracking.viewport?.sample,
                  scrollTracking.follow.shouldRepin(at: sample, driver: scrollTracking.driver) else { return }
            scrollToLatest(proxy)
        }
    }

    private func cancelPendingFollow() {
        scrollTracking.pendingFollow?.cancel()
        scrollTracking.pendingFollow = nil
    }

    private func scrollToLatest(_ proxy: ScrollViewProxy, animated: Bool = false, newest: String? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        scrollTracking.lastFollow = now
        // Putting the final marker at the top clamps to the actual bottom
        // even when the lazy stack has only estimated the marker's position.
        let scroll = { proxy.scrollTo(TranscriptAnchor.latest, anchor: .top) }
        if animated && !reduceMotion {
            let duration = 0.3
            let jumpUntil = now + duration
            scrollTracking.appJumpUntil = jumpUntil
            if #available(macOS 15.0, *) {
                withAnimation(.smooth(duration: duration), scroll)
            } else {
                updateScrollPhase(.animation, settled: nil, newest: newest, proxy: proxy)
                withAnimation(.smooth(duration: duration), scroll)
                // A SwiftUI transaction completion can precede the native scroll.
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(duration))
                    guard scrollTracking.driver == .animation, scrollTracking.appJumpUntil == jumpUntil else { return }
                    updateScrollPhase(.system, settled: scrollTracking.viewport?.sample, newest: newest, proxy: proxy)
                }
            }
        } else {
            withoutScrollAnimation(scroll)
        }
    }

    private func withoutScrollAnimation(_ action: () -> Void) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction, action)
    }
}

private enum TranscriptAnchor: Hashable {
    case message(String)
    case latest
}

private enum TranscriptScrollSpace: Hashable {
    case viewport
}

// Geometry changes on every frame.  Only the follow button observes
// the pause state, so showing it cannot relayout the lazy transcript.
@Observable
private final class TranscriptScrollTracking {
    var follow = BottomFollow()
    @ObservationIgnored var viewport: TranscriptViewport?
    @ObservationIgnored var motion = TranscriptScrollMotion()
    @ObservationIgnored var upwardStart: TranscriptScrollSample?
    @ObservationIgnored var driver: TranscriptScrollDriver = .system
    @ObservationIgnored var historyRestore: TranscriptHistoryRestore?
    @ObservationIgnored var lastFollow: Double?
    @ObservationIgnored var pendingFollow: Task<Void, Never>?
    @ObservationIgnored var appJumpUntil: Double = 0
    @ObservationIgnored var unaskedAnimation = false
}

private struct MacTranscriptLatestButton: View {
    let tracking: TranscriptScrollTracking
    let jump: () -> Void

    var body: some View {
        if !tracking.follow.isFollowing {
            Button("Jump to Latest", systemImage: "arrow.down", action: jump)
                .buttonStyle(.bordered)
                .help("Scroll to the latest messages in this conversation")
                .padding(12)
        }
    }
}

private struct TranscriptHistoryRestore {
    let id = UUID()
    var messageId: String
    var top: CGFloat?
}

private struct TranscriptViewport: Equatable {
    var top: CGFloat
    var contentHeight: CGFloat
    var viewportHeight: CGFloat

    var sample: TranscriptScrollSample {
        .geometry(
            contentOffsetY: -top, contentHeight: contentHeight, containerHeight: viewportHeight,
            insetTop: 0, insetBottom: 0
        )
    }

    func onlyScrolled(from previous: TranscriptViewport) -> Bool {
        abs(contentHeight - previous.contentHeight) <= 0.5
            && abs(viewportHeight - previous.viewportHeight) <= 0.5
            && sample.offset != previous.sample.offset
    }
}

private struct TranscriptViewportKey: PreferenceKey {
    static let defaultValue: TranscriptViewport? = nil

    static func reduce(value: inout TranscriptViewport?, nextValue: () -> TranscriptViewport?) {
        value = nextValue() ?? value
    }
}

private struct MacTranscriptScrollAnchors: ViewModifier {
    let phaseChanged: (TranscriptScrollDriver, TranscriptScrollSample?) -> Void

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content
                .defaultScrollAnchor(.top, for: .alignment)
                .defaultScrollAnchor(.top, for: .sizeChanges)
                .onScrollPhaseChange { _, phase, context in
                    switch phase {
                    case .tracking, .interacting: phaseChanged(.finger, nil)
                    case .decelerating: phaseChanged(.momentum, nil)
                    case .animating: phaseChanged(.animation, nil)
                    case .idle:
                        let geometry = context.geometry
                        phaseChanged(.system, .geometry(
                            contentOffsetY: geometry.visibleRect.minY, contentHeight: geometry.contentSize.height,
                            containerHeight: geometry.visibleRect.height, insetTop: geometry.contentInsets.top,
                            insetBottom: geometry.contentInsets.bottom
                        ))
                    @unknown default: break
                    }
                }
        } else {
            content
        }
    }
}

private struct MacTranscriptLiveScroll: NSViewRepresentable {
    let phaseChanged: (TranscriptScrollDriver) -> Void

    func makeNSView(context: Context) -> Observer {
        let view = Observer(frame: .zero)
        view.phaseChanged = phaseChanged
        return view
    }

    func updateNSView(_ view: Observer, context: Context) {
        view.phaseChanged = phaseChanged
        view.observeEnclosingScrollView()
    }

    static func dismantleNSView(_ view: Observer, coordinator: ()) {
        view.stopObserving()
        view.phaseChanged = nil
    }

    final class Observer: NSView {
        var phaseChanged: ((TranscriptScrollDriver) -> Void)?
        private weak var observedScrollView: NSScrollView?
        private var isTracking = false
        private var settlement: Task<Void, Never>?

        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            observeEnclosingScrollView()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observeEnclosingScrollView()
        }

        func observeEnclosingScrollView() {
            let scrollView = window == nil ? nil : enclosingScrollView
            guard scrollView !== observedScrollView else { return }
            stopObserving()
            guard let scrollView else { return }
            observedScrollView = scrollView

            for name in [NSScrollView.willStartLiveScrollNotification,
                         NSScrollView.didLiveScrollNotification,
                         NSScrollView.didEndLiveScrollNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(liveScroll(_:)), name: name, object: scrollView)
            }
        }

        func stopObserving() {
            NotificationCenter.default.removeObserver(self)
            observedScrollView = nil
            isTracking = false
            settlement?.cancel()
            settlement = nil
        }

        @objc private func liveScroll(_ notification: Notification) {
            if notification.name == NSScrollView.willStartLiveScrollNotification {
                isTracking = true
                settlement?.cancel()
                settlement = nil
                phaseChanged?(.finger)
            } else if notification.name == NSScrollView.didEndLiveScrollNotification {
                isTracking = false
                settleAfterScroll()
            } else {
                let event = NSApp.currentEvent
                let coasting = event?.type == .scrollWheel && event?.momentumPhase.isEmpty == false
                phaseChanged?(coasting ? .momentum : .finger)
                // Discrete mouse wheels can emit movement without a start or end.
                if !isTracking { settleAfterScroll() }
            }
        }

        private func settleAfterScroll() {
            settlement?.cancel()
            settlement = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(LegacyScrollActivity.lapse))
                guard !Task.isCancelled, let self else { return }
                settlement = nil
                phaseChanged?(.system)
            }
        }
    }
}
