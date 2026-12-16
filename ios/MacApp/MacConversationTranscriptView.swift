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

    private var threadId: String { target.threadId }
    private var messages: [Message] { session.state.transcript(forThread: threadId) }
    private var reasoning: String? { session.state.reasoning[threadId] }
    private var streaming: String? { session.state.streaming[threadId] }
    private var canStartConversation: Bool {
        session.canSubmitMessage && session.viewedThreadSendRoute != .readOnly
            && (!session.isViewingOtherThread || session.isViewingNativeThread || session.viewedThreadSendRoute != nil)
    }

    var body: some View {
        transcript
            .sheet(item: $imagePreview) { request in
                MacConversationImageGallery(request: request)
            }
            .onChange(of: session.composerTarget) { _, _ in imagePreview = nil }
            .onChange(of: session.status.isConnected) { _, connected in
                if !connected { imagePreview = nil }
            }
    }

    @ViewBuilder private var transcript: some View {
        if messages.isEmpty, reasoning?.isEmpty != false, streaming?.isEmpty != false {
            emptyState
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let items = groupActivityRuns(messages)
            let messageIndices = Dictionary(
                messages.enumerated().map { ($1.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            // The sibling versions of the whole transcript, indexed once for
            // this render rather than rescanned for every row.
            let versionGroups = MacVersionGroups(transcript: messages)
            GeometryReader { available in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 14) {
                            historyControl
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
                                        messageIndices: messageIndices,
                                        versionGroups: versionGroups
                                    )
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
                                    updateLegacyScrollPhase(driver, proxy: proxy)
                                }
                                .frame(width: 0, height: 0)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                            }
                        }
                    }
                    .coordinateSpace(name: TranscriptScrollSpace.viewport)
                    .modifier(MacTranscriptScrollAnchors { driver, settled in
                        updateScrollPhase(driver, settled: settled, proxy: proxy)
                    })
                    .onPreferenceChange(TranscriptViewportKey.self) { viewport in
                        updateViewport(viewport, proxy: proxy)
                    }
                    .task {
                        // A bottom anchor can reapply when the lazy stack grows.
                        // Open at the latest message using the normal follow path.
                        await Task.yield()
                        if !Task.isCancelled { scheduleFollow(proxy) }
                    }
                    .onChange(of: messageToRestore) { _, messageId in
                        guard let messageId else { return }
                        if let row = transcriptRowId(containing: messageId, in: items) {
                            // The restoring scroll establishes a new baseline, so it cannot resume following.
                            scrollTracking.viewport = nil
                            withoutScrollAnimation { proxy.scrollTo(TranscriptAnchor.message(row), anchor: .top) }
                        }
                        messageToRestore = nil
                    }
                    .onDisappear {
                        if #unavailable(macOS 15.0) {
                            updateScrollPhase(.system, settled: nil, proxy: proxy)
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
                            scrollToLatest(proxy, animated: true)
                        }
                    }
                }
            }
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
    private var historyControl: some View {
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
                        guard let target = session.composerTarget, target.threadId == threadId,
                              let oldest = messages.first?.id, scrollTracking.historyRestore == nil,
                              !session.loadingOlderTranscripts.contains(threadId) else { return }
                        let pending = TranscriptHistoryRestore(messageId: oldest, top: scrollTracking.viewport?.top)
                        scrollTracking.historyRestore = pending
                        scrollTracking.follow.leaveBottom(newestSettledId: BottomFollow.newestSettledId(in: messages))
                        cancelPendingFollow()
                        Task {
                            let anchor = await session.loadOlderTranscript(for: target)
                            guard scrollTracking.historyRestore?.id == pending.id else { return }
                            scrollTracking.historyRestore = nil
                            messageToRestore = anchor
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
        messageIndices: [String: Int],
        versionGroups: MacVersionGroups
    ) -> some View {
        switch item {
        case .run(_, let messages):
            MacTranscriptActivityRunView(messages: messages)
        case .message(let message) where message.kind == .activity:
            MacTranscriptActivityView(message: message)
        case .message(let message) where message.kind == .screen:
            MacTranscriptScreenshotView(message: message, target: target) {
                openImage(.init(messageID: message.id, origin: .screenshot))
            }
        case .message(let message):
            // A message that carried files says so in its text,  so the
            // window splits the files out and draws them beside the words.
            let split = ChatAttachments.split(message.text ?? "")
            let context = actionContext(for: message, versionGroups: versionGroups)
            MacMessageBubbleView(
                message: message,
                target: target,
                senderName: message.from?.name ?? session.activeTitle,
                speakerName: message.from?.name ?? session.activeTitle,
                renderedBlocks: session.transcriptEngine.renderedBlocks(for: message, text: split.display),
                compactSettled: messageIndices[message.id].map {
                    MacContextFill.compactSettled(message, in: messages, at: $0)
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
                }
            )
        }
    }

    private func openImage(_ id: ConversationImage.ID) {
        guard session.conversationImages(for: target).contains(where: { $0.id == id }) else { return }
        imagePreview = MacConversationImageGallery.Request(target: target, start: id)
    }

    /// What one message offers, read from the state the window already holds.
    private func actionContext(
        for message: Message,
        versionGroups: MacVersionGroups
    ) -> MacConversationActionContext {
        session.conversationContext(for: message, threadId: threadId, versionGroups: versionGroups)
    }

    private var isRestoringHistory: Bool {
        scrollTracking.historyRestore != nil || messageToRestore != nil
    }

    private func updateViewport(_ next: TranscriptViewport?, proxy: ScrollViewProxy) {
        guard let next else { return }
        let previous = scrollTracking.viewport
        scrollTracking.viewport = next
        if let restoring = scrollTracking.historyRestore, let origin = restoring.top,
           messages.first?.id == restoring.messageId, abs(next.top - origin) > 40 {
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
                newestSettledId: BottomFollow.newestSettledId(in: messages)
            )
        }
        if nextFollow != scrollTracking.follow { scrollTracking.follow = nextFollow }
        if !nextFollow.isFollowing { cancelPendingFollow() }
        if nextFollow.shouldRepin(at: sample, driver: driver) {
            scheduleFollow(proxy)
        }
    }

    private func updateScrollPhase(_ driver: TranscriptScrollDriver, settled: TranscriptScrollSample?, proxy: ScrollViewProxy) {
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
            nextFollow.unaskedScrollEnded(at: settled, newestSettledId: BottomFollow.newestSettledId(in: messages))
        }
        nextFollow.settled(at: settled)
        if nextFollow != scrollTracking.follow { scrollTracking.follow = nextFollow }
        if nextFollow.shouldRepin(at: settled, driver: .system) { scheduleFollow(proxy) }
    }

    private func updateLegacyScrollPhase(_ driver: TranscriptScrollDriver, proxy: ScrollViewProxy) {
        if driver == .system {
            // A delayed wheel settlement cannot end a newer Jump to Latest.
            guard scrollTracking.driver == .finger || scrollTracking.driver == .momentum else { return }
            updateScrollPhase(.system, settled: scrollTracking.viewport?.sample, proxy: proxy)
        } else if driver != scrollTracking.driver {
            updateScrollPhase(driver, settled: nil, proxy: proxy)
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

    private func scrollToLatest(_ proxy: ScrollViewProxy, animated: Bool = false) {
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
                updateScrollPhase(.animation, settled: nil, proxy: proxy)
                withAnimation(.smooth(duration: duration), scroll)
                // A SwiftUI transaction completion can precede the native scroll.
                Task { @MainActor in
                    try? await Task.sleep(for: .seconds(duration))
                    guard scrollTracking.driver == .animation, scrollTracking.appJumpUntil == jumpUntil else { return }
                    updateScrollPhase(.system, settled: scrollTracking.viewport?.sample, proxy: proxy)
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
