import CompanionCore
import SwiftUI

struct MacConversationTranscriptView: View {
    let threadId: String
    @Binding var inputText: String
    @EnvironmentObject private var session: MacSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrollTracking = TranscriptScrollTracking()
    @State private var isNearLatest = true
    @State private var messageToRestore: String?

    private var messages: [Message] { session.state.messages[threadId] ?? [] }
    private var reasoning: String? { session.state.reasoning[threadId] }
    private var streaming: String? { session.state.streaming[threadId] }
    private var canStartConversation: Bool {
        session.canSubmitMessage && session.viewedThreadSendRoute != .readOnly
            && (!session.isViewingOtherThread || session.isViewingNativeThread || session.viewedThreadSendRoute != nil)
    }

    var body: some View {
        if messages.isEmpty, reasoning?.isEmpty != false, streaming?.isEmpty != false {
            emptyState
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let items = groupActivityRuns(messages)
            let messageIndices = Dictionary(
                messages.enumerated().map { ($1.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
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
                                    transcriptRow(item, messageIndices: messageIndices)
                                }
                                .id(TranscriptAnchor.message(item.id))
                            }
                            liveContent
                            Color.clear
                                .frame(height: 1)
                                .accessibilityHidden(true)
                                .id(TranscriptAnchor.latest)
                        }
                        .frame(maxWidth: 760)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 16)
                        .frame(maxWidth: .infinity)
                        .background {
                            GeometryReader { content in
                                let bounds = content.frame(in: .named(TranscriptScrollSpace.viewport))
                                Color.clear.preference(
                                    key: TranscriptViewportKey.self,
                                    value: TranscriptViewport(
                                        top: bounds.minY, distanceToBottom: bounds.maxY - available.size.height
                                    )
                                )
                            }
                        }
                    }
                    .coordinateSpace(name: TranscriptScrollSpace.viewport)
                    .modifier(MacTranscriptScrollAnchors())
                    .onPreferenceChange(TranscriptViewportKey.self, perform: updateViewport)
                    .task {
                        if #unavailable(macOS 15.0) {
                            // The older default anchor also repositions on
                            // content growth.  Set only the opening position.
                            await Task.yield()
                            if !Task.isCancelled { scrollToLatest(proxy) }
                        }
                    }
                    .onChange(of: messageToRestore) { _, messageId in
                        guard let messageId else { return }
                        if let row = transcriptRowId(containing: messageId, in: items) {
                            proxy.scrollTo(TranscriptAnchor.message(row), anchor: .top)
                        }
                        messageToRestore = nil
                    }
                    .onChange(of: messages.last?.id) { _, _ in
                        if shouldFollowLatest { scrollToLatest(proxy, animated: true) }
                    }
                    .onChange(of: streaming) { _, text in
                        if shouldFollowLatest, text?.isEmpty == false { scrollToLatest(proxy) }
                    }
                    .onChange(of: reasoning?.isEmpty == false) { _, hasReasoning in
                        if shouldFollowLatest, hasReasoning, streaming?.isEmpty != false { scrollToLatest(proxy) }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if !isNearLatest {
                            Button("Jump to Latest", systemImage: "arrow.down") {
                                scrollTracking.historyRestore = nil
                                messageToRestore = nil
                                scrollToLatest(proxy, animated: true)
                            }
                            .buttonStyle(.bordered)
                            .help("Scroll to the latest messages in this conversation")
                            .padding(12)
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
                        let pending = TranscriptHistoryRestore(messageId: oldest, top: scrollTracking.top)
                        scrollTracking.historyRestore = pending
                        scrollTracking.followsLatest = false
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
    private func transcriptRow(_ item: TranscriptItem, messageIndices: [String: Int]) -> some View {
        switch item {
        case .run(_, let messages):
            MacTranscriptActivityRunView(messages: messages)
        case .message(let message) where message.kind == .activity:
            MacTranscriptActivityView(message: message)
        case .message(let message) where message.kind == .screen:
            MacTranscriptScreenshotView(message: message, threadId: threadId)
        case .message(let message):
            MacMessageBubbleView(
                message: message,
                threadId: threadId,
                senderName: message.from?.name ?? session.activeTitle,
                speakerName: message.from?.name ?? session.activeTitle,
                renderedBlocks: session.transcriptEngine.renderedBlocks(for: message),
                compactSettled: messageIndices[message.id].map {
                    MacContextFill.compactSettled(message, in: messages, at: $0)
                } ?? false,
                onQuoteInReply: { text in
                    inputText = MacTranscriptContextMenuBuilder.applyQuoteInReply(text, to: inputText)
                }
            )
        }
    }

    private var shouldFollowLatest: Bool {
        scrollTracking.followsLatest && scrollTracking.historyRestore == nil && messageToRestore == nil
    }

    private func updateViewport(_ next: TranscriptViewport?) {
        guard let next else { return }
        if let restoring = scrollTracking.historyRestore, let origin = restoring.top,
           messages.first?.id == restoring.messageId, abs(next.top - origin) > 40 {
            // Leave a later scroll where the reader put it.  Small layout
            // shifts, such as swapping the load button for progress, are fine.
            scrollTracking.historyRestore = nil
        }
        if next.isNearLatest {
            scrollTracking.followsLatest = true
            scrollTracking.topNearLatest = next.top
        } else if let latestTop = scrollTracking.topNearLatest, next.top > latestTop + 0.5 {
            // Scrolling toward older messages moves the content's top down.
            // Growth at the live end can leave the top where it was.
            scrollTracking.followsLatest = false
        }
        scrollTracking.top = next.top
        if isNearLatest != next.isNearLatest { isNearLatest = next.isNearLatest }
    }

    private func scrollToLatest(_ proxy: ScrollViewProxy, animated: Bool = false) {
        scrollTracking.followsLatest = true
        withAnimation(animated && !reduceMotion ? .smooth : nil) {
            proxy.scrollTo(TranscriptAnchor.latest, anchor: .bottom)
        }
    }
}

private enum TranscriptAnchor: Hashable {
    case message(String)
    case latest
}

private enum TranscriptScrollSpace: Hashable {
    case viewport
}

// Scrolling can update the geometry on every frame.  Only crossing the visible
// threshold re-renders the transcript and its Jump to Latest control.
private final class TranscriptScrollTracking {
    var top: CGFloat?
    var topNearLatest: CGFloat?
    var followsLatest = true
    var historyRestore: TranscriptHistoryRestore?
}

private struct TranscriptHistoryRestore {
    let id = UUID()
    var messageId: String
    var top: CGFloat?
}

private struct TranscriptViewport: Equatable {
    var top: CGFloat
    var distanceToBottom: CGFloat
    var isNearLatest: Bool { distanceToBottom <= 64 }
}

private struct TranscriptViewportKey: PreferenceKey {
    static let defaultValue: TranscriptViewport? = nil

    static func reduce(value: inout TranscriptViewport?, nextValue: () -> TranscriptViewport?) {
        value = nextValue() ?? value
    }
}

private struct MacTranscriptScrollAnchors: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.top, for: .alignment)
        } else {
            content
        }
    }
}
