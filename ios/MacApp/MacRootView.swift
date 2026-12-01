import SwiftUI
import CompanionCore
#if os(macOS)
import AppKit
#endif

public struct MacRootView: View {
    @EnvironmentObject private var session: MacSession
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif

    public init() {}

    public var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            MacSidebarView()
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
        } content: {
            MacThreadListView()
                .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 360)
        } detail: {
            HSplitView {
                MacDetailChatView(inputText: $session.composerDraft)
                    .frame(minWidth: 400)

                if session.showCuaViewer {
                    MacCuaInspectorView()
                        .frame(minWidth: 320, idealWidth: 380)
                }
            }
        }
        .navigationTitle(session.activeTitle)
        .sheet(isPresented: $session.isPresentingNewRoom) {
            MacNewRoomSheet()
        }
        .sheet(item: $session.botEditor) { target in
            MacBotEditorSheet(target: target)
        }
        .alert(
            session.botToDelete.map { "Delete \($0.bot.name)?" } ?? "Delete Bot?",
            isPresented: Binding(
                get: { session.botToDelete != nil },
                set: { if !$0 { session.botToDelete = nil } }
            ),
            presenting: session.botToDelete
        ) { target in
            Button("Delete Bot", role: .destructive) {
                Task { await session.deleteBot(target) }
            }
            .help("Permanently remove this bot and its conversations")
            Button("Cancel", role: .cancel) {}
                .help("Close without deleting the bot")
        } message: { _ in
            Text("This permanently deletes the bot and its conversations and stops its scheduled work.")
        }
        .onAppear {
            #if os(macOS)
            session.registerSettingsSceneOpener { openSettings() }
            #endif
        }
        .onOpenURL { url in
            #if os(macOS)
            session.registerSettingsSceneOpener { openSettings() }
            #endif
            session.routeSettingsDeepLink(url)
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button(
                    session.showCuaViewer ? "Hide Desktop Viewer" : "Show Desktop Viewer",
                    systemImage: session.showCuaViewer ? "display.fill" : "display"
                ) {
                    withAnimation(.smooth) {
                        session.showCuaViewer.toggle()
                    }
                }
                .labelStyle(.iconOnly)
                .help(session.showCuaViewer ? "Close the Computer Use viewer" : "View the bot’s desktop activity")
            }
            ToolbarItem(placement: .automatic) {
                MacStatusPillView(
                    kind: session.status.statusPillKind,
                    detailText: session.status.displayText
                )
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Reconnect", systemImage: "arrow.clockwise", action: session.reconnect)
                    .labelStyle(.iconOnly)
                    .help("Refresh the connection to the fleet shown in this window")
            }
        }
    }
}

struct MacStatusPillView: View {
    let kind: MacStatusPillKind
    var detailText: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(pillColor)
                .frame(width: 8, height: 8)
            Image(systemName: kind.symbolName)
                .font(.caption2)
                .foregroundColor(pillColor)
            Text(detailText ?? kind.label)
                .font(.caption)
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(pillColor.opacity(0.12))
        .clipShape(Capsule())
        .help(detailText ?? kind.label)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(kind.accessibilityLabel(detailText: detailText))
    }

    private var pillColor: Color {
        switch kind {
        case .connected: return .green
        case .reconnecting: return .yellow
        case .offline: return .gray
        case .error: return .red
        }
    }
}

// MARK: - Sidebar (macOS 26 Liquid Glass aware, macOS 14 standard sidebar fallback)

struct MacSidebarView: View {
    @EnvironmentObject private var session: MacSession
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $session.selection) {
                Section("Bots") {
                    if session.state.bots.isEmpty {
                        Text("No bots loaded")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .padding(.vertical, 8)
                    } else {
                        ForEach(session.state.bots) { bot in
                            // The pill and the mascot expression come from ONE
                            // scan of the bot's thread, not two.
                            let pill = MacSidebarStatusPill.forBot(
                                bot,
                                in: session.state,
                                isConnected: session.status.isConnected
                            )
                            let hasReasoning = (session.state.reasoning[bot.threadId]?.isEmpty == false)
                            let mascotExpression = MacMascotExpression.resolve(
                                for: bot,
                                hasPendingCard: pill.kind == .waiting,
                                hasReasoning: hasReasoning,
                                isConnected: session.status.isConnected
                            )
                            MacBotRowView(
                                bot: bot,
                                pill: pill,
                                mascotExpression: mascotExpression
                            )
                            .tag(SidebarSelection.bot(bot.id))
                            .contextMenu {
                                if session.canManageBots {
                                    MacBotMenuActions(bot: bot)
                                }
                            }
                        }
                    }
                }

                if !session.state.rooms.isEmpty {
                    Section("Rooms") {
                        ForEach(session.state.rooms) { room in
                            HStack {
                                Image(systemName: "person.3.fill")
                                    .foregroundColor(.accentColor)
                                Text(room.name)
                                    .font(.body)
                                Spacer()
                                if room.unread {
                                    Circle()
                                        .fill(Color.accentColor)
                                        .frame(width: 8, height: 8)
                                }
                            }
                            .tag(SidebarSelection.room(room.id))
                        }
                    }
                }
            }
            .listStyle(.sidebar)

            Divider()

            HStack(spacing: 8) {
                Button(action: {
                    #if os(macOS)
                    session.registerSettingsSceneOpener { openSettings() }
                    #endif
                    session.activeSettingsSection = .general
                    //  Choosing the section is not enough:  the Settings
                    //  window has to open, or the button does nothing.
                    session.presentSettingsScene()
                }) {
                    Label("Settings", systemImage: "gearshape")
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open Settings (⌘,)")
                .accessibilityLabel("Settings")

                Spacer()

                if let dockBadge = session.unreadSummary.dockBadgeLabel {
                    Text(dockBadge)
                        .font(.caption2.bold())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.18))
                        .clipShape(Capsule())
                }

                Button("New Bot…", systemImage: "plus", action: session.presentNewBot)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(!session.canManageBots || session.isCreatingBot)
                    .help(session.status.isConnected ? "Open the form to name a new bot" : "Connect to a fleet to create a bot")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                session.capabilities.supportsLiquidGlassSidebar
                    ? Color.clear
                    : Color(NSColor.windowBackgroundColor)
            )

            if let fleetError = session.fleetActionErrorMessage {
                Text(fleetError)
                    .font(.caption)
                    .foregroundColor(.red)
                    .lineLimit(3)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .accessibilityLabel("Fleet action failed: \(fleetError)")
            } else if let fleetNotice = session.fleetActionNotice {
                Text(fleetNotice)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
                    .accessibilityLabel("Fleet action finished: \(fleetNotice)")
            }
        }
        .task { await session.refreshModelWindows() }
    }
}

struct MacBotMenuActions: View {
    @EnvironmentObject private var session: MacSession
    let bot: Bot

    var body: some View {
        Button("Bot Settings…", systemImage: "gearshape") {
            session.presentBotSettings(bot)
        }
        .help("Edit this bot’s profile and notifications")
        Divider()
        Button(role: .destructive, action: { session.confirmDeleteBot(bot) }) {
            Label("Delete Bot…", systemImage: "trash")
        }
        .help("Review the permanent deletion of this bot")
    }
}

struct MacBotRowView: View {
    let bot: Bot
    let pill: MacSidebarStatusPill
    let mascotExpression: MacMascotExpression
    @EnvironmentObject private var session: MacSession

    var body: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: mascotExpression.symbolName)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 24, height: 24)
                    .foregroundColor(.accentColor)
                    .padding(4)
                    .background(Color.accentColor.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .help(mascotExpression.displayLabel)

                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                    .overlay(Circle().stroke(Color(NSColor.windowBackgroundColor), lineWidth: 1.5))
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(bot.name), \(mascotExpression.displayLabel), \(pill.text)")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(bot.name)
                        .font(.body)
                        .fontWeight(bot.unread ? .semibold : .medium)
                        .lineLimit(1)

                    if bot.unread {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 6, height: 6)
                    }
                    if let fill = MacContextFill.percent(for: bot, windows: session.modelWindows) {
                        MacContextFillBadge(percent: fill)
                    }
                }

                HStack(spacing: 6) {
                    Text(pill.text)
                        .font(.caption2)
                        .foregroundColor(statusDotColor)
                    Text("·")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Text(bot.modelSelection.model)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private var statusDotColor: Color {
        switch pill.kind {
        case .waiting: return .red
        case .working: return .orange
        case .thinking: return .purple
        case .idle: return .green
        case .off, .offline: return .gray
        }
    }
}

// MARK: - Threads / Channels List

struct MacThreadListView: View {
    @EnvironmentObject private var session: MacSession

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if session.activeThreadId != nil {
                HStack(spacing: 10) {
                    if let bot = session.activeBot {
                        let pill = MacSidebarStatusPill.forBot(
                            bot,
                            in: session.state,
                            isConnected: session.status.isConnected
                        )
                        let activeExpression = MacMascotExpression.resolve(
                            for: bot,
                            hasPendingCard: pill.kind == .waiting,
                            hasReasoning: (session.activeReasoningText?.isEmpty == false),
                            isConnected: session.status.isConnected
                        )
                        Image(systemName: activeExpression.symbolName)
                            .font(.headline)
                            .foregroundColor(.accentColor)
                            .frame(width: 26, height: 26)
                            .background(Color.accentColor.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            .help(activeExpression.displayLabel)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.activeTitle)
                            .font(.headline)
                        if !session.activeSubtitle.isEmpty {
                            Text(session.activeSubtitle)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, session.activeBot == nil ? 12 : 7)

                if let bot = session.activeBot {
                    Menu("Bot Actions", systemImage: "ellipsis.circle") {
                        MacBotMenuActions(bot: bot)
                    }
                    .controlSize(.small)
                    .disabled(!session.canManageBots)
                    .help("Open settings or delete \(bot.name)")
                    .accessibilityLabel("Bot Actions for \(bot.name)")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                }

                Divider()

                List {
                    Section("Conversations") {
                        if session.activeMainThreadId != nil {
                            Button(action: { session.selectMainThread() }) {
                                HStack {
                                    Label("Main Thread", systemImage: "bubble.left.and.bubble.right.fill")
                                    Spacer()
                                    if session.activeThreadId == session.activeMainThreadId {
                                        Image(systemName: "checkmark")
                                            .font(.caption)
                                            .foregroundColor(.accentColor)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Main Thread")
                            .help("Open the primary conversation")
                        } else {
                            HStack {
                                Label("Main Thread", systemImage: "bubble.left.and.bubble.right.fill")
                                Spacer()
                                Text("No conversation yet")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        // A bot's other conversations, opened on the phone or
                        // the web, are listed beside its Main Thread and read
                        // without moving the bot's active one (BF-2727).
                        ForEach(session.activeBot.map(MacThreadList.otherThreads(of:)) ?? [], id: \.threadId) { task in
                            Button {
                                session.viewThread(task)
                            } label: {
                                HStack {
                                    Label(MacThreadList.title(task), systemImage: "bubble")
                                        .lineLimit(1)
                                    Spacer()
                                    if session.selectedThreadId == task.threadId {
                                        Image(systemName: "checkmark")
                                            .font(.caption)
                                            .foregroundColor(.accentColor)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(MacThreadList.title(task))
                            .help("Open \(MacThreadList.title(task))")
                        }
                    }

                    if let threadId = session.activeThreadId, let jobs = session.state.jobsByThread[threadId], !jobs.isEmpty {
                        Section("Background Jobs") {
                            ForEach(jobs) { job in
                                HStack {
                                    Circle()
                                        .fill(job.status == .running ? Color.blue : Color.gray)
                                        .frame(width: 6, height: 6)
                                    Text(job.label)
                                        .font(.subheadline)
                                    Spacer()
                                }
                            }
                        }
                    }
                }
                .listStyle(.inset)
            } else {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "sidebar.left")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    Text("Select a conversation")
                        .font(.title3)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}

/// The bar over the transcript while the window reads one of a bot's other
/// conversations (BF-2727).  It names what is on screen, says what a send
/// from here does, and offers the ways on: a retry when the conversation's
/// page could not be read, back to the active conversation, or, where a
/// harness can move it and the bot is idle, making this one active.
struct MacViewingThreadBanner: View {
    @EnvironmentObject private var session: MacSession
    let task: BotTask

    private var bot: Bot? { session.activeBot }

    private var note: String {
        if session.viewedThreadPageIsMissing {
            return "This conversation could not be loaded."
        }
        if session.isViewingNativeThread {
            return "Messages go to this conversation."
        }
        switch session.viewedThreadSendRoute {
        case .readOnly:
            return bot?.busy == true
                ? "\(bot?.name ?? "The bot") is working in its active conversation, and this one is read-only here."
                : "This is not the active conversation, so it is read-only here."
        case .perContext:
            return "\(bot?.name ?? "The bot") is working in its active conversation, so a message sent here waits in this one."
        case .switchThenSend:
            return "Sending here makes this the active conversation."
        case .none:
            return "Reconnect to send to this conversation."
        }
    }

    private var switchHelp: String {
        if bot?.busy == true { return "Let this turn finish first" }
        return "Make this the conversation the bot answers in"
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "eye")
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Viewing “\(MacThreadList.title(task))”")
                    .font(.subheadline)
                Text(note)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Spacer(minLength: 0)
            if session.viewedThreadPageIsMissing {
                Button("Try Again") { session.viewThread(task) }
                    .help("Reload this conversation")
            }
            Button("Back to Active Conversation") { session.showActiveThread() }
                .help("Return to the bot’s active conversation")
            if !session.isViewingNativeThread {
                Button("Switch to This Conversation") {
                    guard let target = session.composerTarget else { return }
                    Task { await session.switchToViewedThread(target) }
                }
                .disabled(!session.canSwitchViewedThread)
                .help(switchHelp)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.08))
    }
}

// MARK: - Detail Chat View

struct MacDetailChatView: View {
    @EnvironmentObject private var session: MacSession
    @Binding var inputText: String

    private var conversationTitle: String {
        if let room = session.activeRoom { return room.name }
        if let task = session.viewedThread { return MacThreadList.title(task) }
        return "Main Thread"
    }

    var body: some View {
        VStack(spacing: 0) {
            if let threadId = session.activeThreadId {
                conversationHeader
                Divider()
                transcript(threadId: threadId)
                    .id(threadId)

                Divider()

                if let task = session.viewedThread {
                    // This conversation keeps its own transcript and send route.
                    MacViewingThreadBanner(task: task)
                    if session.viewedThreadQueuedSends.isEmpty == false {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(session.viewedThreadQueuedSends, id: \.queueId) { entry in
                                HStack(spacing: 8) {
                                    Image(systemName: "clock")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .accessibilityHidden(true)
                                    Text(entry.text)
                                        .font(.caption)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Button("Take Back") {
                                        guard let target = session.composerTarget else { return }
                                        Task { await session.cancelQueuedInViewedThread(entry.queueId, target: target) }
                                    }
                                    .buttonStyle(.plain)
                                    .font(.caption)
                                    .help("Remove this message from the send queue")
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 4)
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel("Waiting in this conversation: \(entry.text)")
                            }
                        }
                    }
                    if session.isViewingNativeThread
                        || session.viewedThreadSendRoute == .perContext
                        || session.viewedThreadSendRoute == .switchThenSend {
                        MacComposerBar(inputText: $inputText)
                    }
                } else {
                    if let bot = session.activeBot, session.activeRoom == nil {
                        MacContextMeterStrip(bot: bot, threadId: bot.threadId)
                    }

                    MacComposerBar(inputText: $inputText)
                }
            } else {
                ContentUnavailableView(
                    "No Conversation Selected",
                    systemImage: "bubble.left.and.bubble.right",
                    description: Text("Choose a bot or room in the sidebar.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var conversationHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: session.activeRoom == nil ? "bubble.left" : "person.2")
                .font(.headline)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(conversationTitle)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                    .accessibilityAddTraits(.isHeader)
                if let bot = session.activeBot {
                    Text(bot.name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: 760, alignment: .leading)
        .padding(.horizontal, 22)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    @ViewBuilder
    private func transcript(threadId: String) -> some View {
        let messages = session.activeMessages
        let reasoning = session.activeReasoningText
        let streaming = session.activeStreamingText
        let canStartConversation = session.canSubmitMessage && session.viewedThreadSendRoute != .readOnly
            && (!session.isViewingOtherThread || session.isViewingNativeThread || session.viewedThreadSendRoute != nil)
        if messages.isEmpty, reasoning?.isEmpty != false, streaming?.isEmpty != false {
            Group {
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
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let items = groupActivityRuns(messages)
            let messageIndices = Dictionary(
                messages.enumerated().map { ($1.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 14) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            VStack(spacing: 12) {
                                if transcriptRowStartsAStretch(at: index, in: items) {
                                    Text(item.date, format: .dateTime.month(.abbreviated).day().hour().minute())
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .padding(.vertical, 4)
                                }
                                transcriptRow(item, messages: messages, messageIndices: messageIndices)
                            }
                            .id(item.id)
                        }
                        if let bot = session.activeBot, session.activeRoom == nil, !session.isViewingOtherThread {
                            MacContextNoteBanner(bot: bot, threadId: bot.threadId)
                        }
                        if let reasoning, !reasoning.isEmpty {
                            MacReasoningChamberView(reasoning: reasoning)
                                .id("reasoning-anchor")
                        }
                        if let streaming, !streaming.isEmpty {
                            MacStreamingBubbleView(
                                botName: session.activeTitle,
                                renderedBlocks: session.transcriptEngine.updateStreamingText(
                                    streaming,
                                    messageId: "streaming:\(threadId)"
                                )
                            )
                            .id("streaming-anchor")
                        }
                    }
                    .frame(maxWidth: 760)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 16)
                    .frame(maxWidth: .infinity)
                }
                .modifier(MacTranscriptScrollAnchors())
                .onChange(of: messages.last?.id) { _, last in
                    if let last, let rowId = transcriptRowId(containing: last, in: items) {
                        withAnimation(.smooth) {
                            proxy.scrollTo(rowId, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: streaming) { _, text in
                    if text?.isEmpty == false {
                        proxy.scrollTo("streaming-anchor", anchor: .bottom)
                    }
                }
                .onChange(of: reasoning?.isEmpty == false) { _, hasReasoning in
                    if hasReasoning, streaming?.isEmpty != false {
                        proxy.scrollTo("reasoning-anchor", anchor: .bottom)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func transcriptRow(
        _ item: TranscriptItem,
        messages: [Message],
        messageIndices: [String: Int]
    ) -> some View {
        switch item {
        case .run(_, let messages):
            MacTranscriptActivityRunView(messages: messages)
        case .message(let message) where message.kind == .activity:
            MacTranscriptActivityView(message: message)
        case .message(let message):
            MacMessageBubbleView(
                message: message,
                senderName: message.from?.name ?? session.activeBot?.name ?? "Bot",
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
}

private struct MacTranscriptScrollAnchors: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content
                .defaultScrollAnchor(.bottom, for: .initialOffset)
                .defaultScrollAnchor(.top, for: .alignment)
        } else {
            content.defaultScrollAnchor(.bottom)
        }
    }
}

struct MacMessageBubbleView: View {
    let message: Message
    let senderName: String
    let renderedBlocks: [MacRenderedMarkdownBlock]
    var compactSettled = false
    var onQuoteInReply: ((String) -> Void)?

    private var isUser: Bool {
        message.role == .user
    }

    private var author: String {
        switch message.role {
        case .bot: senderName
        case .user: "You"
        case .system: "System"
        }
    }

    var body: some View {
        if message.role == .user, message.command?.name == "compact" {
            Text(ContextMeterMath.compactCopy(settled: compactSettled))
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
        } else {
            bubble
        }
    }

    private var bubble: some View {
        HStack(alignment: .top, spacing: 9) {
            if isUser {
                Spacer(minLength: 36)
            } else {
                Image(systemName: message.role == .system ? "gearshape" : "cpu")
                    .font(.caption.weight(.medium))
                    .frame(width: 26, height: 26)
                    .foregroundStyle(.secondary)
                    .background(Color.secondary.opacity(0.10), in: Circle())
                    .accessibilityHidden(true)
            }

            VStack(alignment: isUser ? .trailing : .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Text(author)
                        .fontWeight(.semibold)
                        .foregroundStyle(.primary)
                    Text(message.date, format: .dateTime.hour().minute())
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .accessibilityElement(children: .combine)

                messageContent
                    .textSelection(.enabled)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)
                    .background(
                        isUser ? Color.accentColor.opacity(0.13) : Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: 12)
                    )
                    .contextMenu {
                        let raw = message.text ?? ""
                        let codeBlocks: [(code: String, language: String?)] = renderedBlocks.compactMap { block in
                            if case .code(let language, let code) = block.block {
                                return (code, language)
                            }
                            return nil
                        }
                        // The context menu belongs to the whole bubble, so it can
                        // only name a code block when there is exactly one:
                        // picking the first of several would copy the wrong
                        // snippet without saying so.  Each code block carries
                        // its own Copy button for that case.
                        let focusedCodeBlock = codeBlocks.count == 1 ? codeBlocks[0] : nil
                        ForEach(
                            Array(
                                MacTranscriptContextMenuBuilder.actions(
                                    messageText: raw,
                                    focusedCodeBlock: focusedCodeBlock
                                ).enumerated()
                            ),
                            id: \.offset
                        ) { _, action in
                            switch action {
                            case .copyText(let text):
                                Button("Copy") {
                                    copyToPasteboard(text)
                                }
                                .help("Copy the message text")
                            case .copyCodeBlock(let code, _):
                                Button("Copy Code Block") {
                                    copyToPasteboard(code)
                                }
                                .help("Copy the code in this message")
                            case .quoteInReply(_):
                                Button("Quote in Reply") {
                                    onQuoteInReply?(raw)
                                }
                                .help("Add the message as a quote in your draft")
                            }
                        }
                    }
            }

            if !isUser { Spacer(minLength: 36) }
        }
    }

    @ViewBuilder
    private var messageContent: some View {
        if let card = message.card {
            VStack(alignment: .leading, spacing: 5) {
                if !renderedBlocks.isEmpty { MarkdownText(renderedBlocks: renderedBlocks) }
                Text(card.title).fontWeight(.semibold)
                if !card.subtitle.isEmpty { Text(card.subtitle).foregroundStyle(.secondary) }
                if let answer = card.answered {
                    Label(answer, systemImage: "checkmark")
                        .font(.callout)
                } else if card.dismissed == true {
                    Text("Dismissed").font(.callout).foregroundStyle(.secondary)
                } else if !card.options.isEmpty {
                    Text(card.options.joined(separator: " · "))
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        } else if message.kind == .screen, renderedBlocks.isEmpty {
            Label("Screenshot Captured", systemImage: "photo")
                .foregroundStyle(.secondary)
        } else {
            MarkdownText(renderedBlocks: renderedBlocks)
        }
    }

    private func copyToPasteboard(_ string: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #endif
    }
}

struct MacStreamingBubbleView: View {
    let botName: String
    let renderedBlocks: [MacRenderedMarkdownBlock]

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "cpu")
                .font(.caption.weight(.medium))
                .frame(width: 26, height: 26)
                .foregroundStyle(.secondary)
                .background(Color.secondary.opacity(0.10), in: Circle())
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(botName)
                        .font(.caption.weight(.semibold))
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("Reply In Progress")
                }

                MarkdownText(renderedBlocks: renderedBlocks)
                    .textSelection(.enabled)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 10)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            }

            Spacer(minLength: 36)
        }
    }
}

struct MacReasoningChamberView: View {
    let reasoning: String
    @State private var isExpanded: Bool = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            Text(reasoning)
                .font(.system(.body, design: .monospaced))
                .foregroundColor(.secondary)
                .padding(.top, 4)
                .textSelection(.enabled)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "brain")
                    .foregroundColor(.purple)
                Text("Thought Process")
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundColor(.secondary)
            }
        }
        .help(isExpanded ? "Hide the turn’s reasoning" : "Show the turn’s reasoning")
        .padding(10)
        .background(Color.purple.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct MacComposerBar: View {
    @EnvironmentObject private var session: MacSession
    @Binding var inputText: String
    @FocusState private var isComposerFocused: Bool

    private var canSend: Bool {
        session.canSubmitMessage && !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var sendHelp: String {
        if !session.status.isConnected { return "Reconnect to send messages" }
        if !session.canSubmitMessage { return "Wait for the current send or turn to finish" }
        return "Send message (⌘Return)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let routeBanner = session.voiceRouteBanner {
                Text(routeBanner)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
            }

            if case .paused(let reason) = session.voiceState {
                Button(action: {
                    if session.voiceEngine.resumeFromPause() {
                        session.voiceState = session.voiceEngine.state
                    }
                }) {
                    Text(reason)
                        .font(.caption)
                        .foregroundColor(.orange)
                }
                .buttonStyle(.plain)
                .help("Resume voice dictation")
                .padding(.horizontal, 12)
            } else if case .failed(let failure) = session.voiceState {
                HStack(spacing: 8) {
                    Text(failure.message)
                        .font(.caption)
                        .foregroundColor(.red)
                    if let actionTitle = failure.actionButtonTitle {
                        Button(actionTitle) {
                            session.openSettingsForVoiceFailure(failure)
                        }
                        .font(.caption.bold())
                        .help("Open settings for voice dictation")
                    }
                }
                .padding(.horizontal, 12)
            }

            HStack(alignment: .bottom, spacing: 9) {
                composerInput

                Button(action: {
                    inputText = session.toggleComposerDictation(currentDraft: inputText)
                }) {
                    Image(systemName: microphoneSymbolName)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 20, height: 20)
                        .padding(4)
                        .foregroundColor(microphoneTintColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(session.voiceState.accessibilityLabel)
                .help(session.voiceState.accessibilityLabel)

                if session.hasActiveTurnOnScreen {
                    Button(action: {
                        guard let target = session.composerStopTarget else { return }
                        Task { await session.stopActiveTurn(in: target) }
                    }) {
                        Image(systemName: "stop.circle.fill")
                            .resizable()
                            .frame(width: 28, height: 28)
                            .foregroundColor(.red)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop Turn")
                    .help("Stop turn")
                } else {
                    Button(action: {
                        guard let target = session.composerTarget else { return }
                        let text = inputText
                        Task {
                            let sent = await session.sendMessage(text, to: target)
                            if sent, session.composerTarget == target, inputText == text {
                                inputText = ""
                            }
                        }
                    }) {
                        Image(systemName: "arrow.up.circle.fill")
                            .resizable()
                            .frame(width: 28, height: 28)
                            .foregroundStyle(canSend ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .keyboardShortcut(.return, modifiers: [.command])
                    .accessibilityLabel("Send Message")
                    .help(sendHelp)
                }
            }
            .padding(12)
        }
        .frame(maxWidth: 804)
        .frame(maxWidth: .infinity)
        .background(Color(NSColor.windowBackgroundColor))
    }

    private var composerInput: some View {
        // A hidden copy measures wrapped lines.  The final marker preserves
        // the blank line after Return while the editor remains scrollable.
        Text(verbatim: inputText + "\u{200B}")
            .font(.body)
            .lineLimit(5)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 38, alignment: .topLeading)
            .padding(.horizontal, 5)
            .hidden()
            .accessibilityHidden(true)
            .overlay(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $inputText)
                        .font(.body)
                        .scrollContentBackground(.hidden)
                        .accessibilityLabel("Message")
                        .focused($isComposerFocused)
                        .onChange(of: session.composerFocusToken) { _, _ in
                            isComposerFocused = true
                        }
                    if inputText.isEmpty {
                        Text("Message \(session.activeTitle)…")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.leading, 5)
                            .padding(.top, 1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            }
            .padding(6)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(isComposerFocused ? Color.accentColor : Color.secondary.opacity(0.25))
                    .allowsHitTesting(false)
            }
    }

    private var microphoneSymbolName: String {
        switch session.voiceState {
        case .recording:
            return "waveform.circle.fill"
        case .starting:
            return "ellipsis.circle"
        case .paused:
            return "pause.circle.fill"
        case .idle, .failed:
            return "mic.circle"
        }
    }

    private var microphoneTintColor: Color {
        switch session.voiceState {
        case .recording: return .red
        case .starting, .paused: return .orange
        case .failed: return .red
        case .idle: return .secondary
        }
    }
}

// MARK: - CUA Inspector View

struct MacCuaInspectorView: View {
    @EnvironmentObject private var session: MacSession

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Computer Use", systemImage: "display")
                    .font(.headline)

                Spacer()

                if session.isCuaStreaming {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 6, height: 6)
                        Text("LIVE")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.red)
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.red.opacity(0.12))
                    .cornerRadius(4)
                }

                Button(role: .destructive, action: { session.triggerCuaEmergencyStop() }) {
                    Image(systemName: "hand.raised.fill")
                }
                .help("Emergency Stop Desktop Control (⌘⇧Esc)")
                .accessibilityLabel("Emergency Stop Desktop Control")

                Button(action: { session.toggleCuaStreaming() }) {
                    Image(systemName: session.isCuaStreaming ? "stop.fill" : "play.fill")
                }
                .help(session.isCuaStreaming ? "Stop live capture" : "Start live capture")
                .accessibilityLabel(session.isCuaStreaming ? "Stop Live Capture" : "Start Live Capture")
            }
            .padding(12)
            .background(Color(NSColor.windowBackgroundColor))

            if let banner = session.cuaRevocationBanner {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                    Text(banner)
                        .font(.caption)
                        .foregroundColor(.primary)
                    Spacer()
                }
                .padding(8)
                .background(Color.orange.opacity(0.15))
            }

            Divider()

            ZStack {
                CuaMetalView(pixelBuffer: session.cuaPixelBuffer)
                    .background(Color.black)

                if session.cuaPixelBuffer == nil {
                    VStack(spacing: 8) {
                        Image(systemName: "display")
                            .font(.system(size: 32))
                            .foregroundColor(.secondary)
                        Text(session.isCuaStreaming ? "Waiting for the first frame…" : "CUA Standby")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                        if !session.isCuaStreaming {
                            Button("Start Live Capture") {
                                session.startCuaStreaming()
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .help("Show live activity from the bot’s desktop")
                            .padding(.top, 4)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack {
                Text(session.cuaStatusMessage ?? (session.isCuaStreaming ? "Live" : "Idle"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            }
            .padding(8)
            .background(Color(NSColor.windowBackgroundColor))
        }
    }
}
