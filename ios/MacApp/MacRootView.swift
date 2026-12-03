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
        .sheet(item: $session.teamImportTarget) { target in
            MacImportBotsSheet(target: target)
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
                Button(action: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        session.showCuaViewer.toggle()
                    }
                }) {
                    Image(systemName: session.showCuaViewer ? "display.fill" : "display")
                }
                .help("Toggle the Computer Use live viewer")
            }
            ToolbarItem(placement: .automatic) {
                MacStatusPillView(
                    kind: session.status.statusPillKind,
                    detailText: session.status.displayText
                )
            }
            ToolbarItem(placement: .primaryAction) {
                Button(action: { session.connect() }) {
                    Image(systemName: "arrow.clockwise")
                }
                .help("Reconnect to local harness")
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

            HStack {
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
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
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

                Button(action: {
                    Task { @MainActor in await session.createBot() }
                }) {
                    Image(systemName: "plus")
                }
                .buttonStyle(.plain)
                .disabled(session.isCreatingBot || !session.status.isConnected)
                .help(session.status.isConnected ? "Add a bot" : "Add a bot (connect first)")
                .accessibilityLabel(session.isCreatingBot ? "Adding a bot" : "Add a bot")
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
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
                .padding(12)

                Divider()

                List {
                    Section("Conversations") {
                        if session.activeMainThreadId != nil {
                            Button(action: { session.selectMainThread() }) {
                                HStack {
                                    Label("Main Thread", systemImage: "bubble.left.and.bubble.right.fill")
                                    Spacer()
                                    if session.selectedThreadId == session.activeMainThreadId {
                                        Image(systemName: "checkmark")
                                            .font(.caption)
                                            .foregroundColor(.accentColor)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Main Thread")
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
            }
            Button("Back to Active Conversation") { session.showActiveThread() }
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

    var body: some View {
        VStack(spacing: 0) {
            if session.activeThreadId != nil {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 16) {
                            ForEach(Array(session.activeMessages.enumerated()), id: \.element.id) { index, message in
                                MacMessageBubbleView(
                                    message: message,
                                    speakerName: message.from?.name ?? session.activeBot?.name,
                                    renderedBlocks: session.transcriptEngine.renderedBlocks(for: message),
                                    compactSettled: MacContextFill.compactSettled(message, in: session.activeMessages, at: index),
                                    onQuoteInReply: { text in
                                        inputText = MacTranscriptContextMenuBuilder.applyQuoteInReply(
                                            text,
                                            to: inputText
                                        )
                                    }
                                )
                                .id(message.id)
                            }
                            if let bot = session.activeBot, session.activeRoom == nil, !session.isViewingOtherThread {
                                MacContextNoteBanner(bot: bot, threadId: bot.threadId)
                            }

                            if let reasoning = session.activeReasoningText, !reasoning.isEmpty {
                                MacReasoningChamberView(reasoning: reasoning)
                            }

                            if let streaming = session.activeStreamingText, !streaming.isEmpty {
                                MacStreamingBubbleView(
                                    botName: session.activeTitle,
                                    renderedBlocks: session.transcriptEngine.updateStreamingText(
                                        streaming,
                                        messageId: "streaming:\(session.activeThreadId ?? "default")"
                                    )
                                )
                                .id("streaming-anchor")
                            }
                        }
                        .padding(16)
                    }
                    .onChange(of: session.activeMessages.count) { _, _ in
                        if let last = session.activeMessages.last {
                            withAnimation(.easeOut(duration: 0.2)) {
                                proxy.scrollTo(last.id, anchor: .bottom)
                            }
                        }
                    }
                    .onChange(of: session.activeStreamingText) { _, _ in
                        proxy.scrollTo("streaming-anchor", anchor: .bottom)
                    }
                }

                Divider()

                factsStrip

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
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 4)
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel("Waiting in this conversation: \(entry.text)")
                            }
                        }
                    }
                    if session.isViewingNativeThread || session.viewedThreadSendRoute != nil {
                        MacComposerBar(inputText: $inputText)
                    }
                } else {
                    if let bot = session.activeBot, session.activeRoom == nil {
                        MacContextMeterStrip(bot: bot, threadId: bot.threadId)
                    }

                    // Composer Bar with Native Voice Dictation
                    MacComposerBar(inputText: $inputText)
                }
            } else {
                VStack(spacing: 12) {
                    Spacer()
                    Image(systemName: "message")
                        .font(.system(size: 40))
                        .foregroundColor(.secondary)
                    Text("No Conversation Selected")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text("Choose a bot or room from the sidebar to view transcripts and start a conversation.")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 360)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var factsStrip: some View {
        ThreadFactsStrip(facts: threadFacts)
    }

    /// Facts for the conversation on screen. A thread that is only being
    /// read does not inherit the bot's working state.
    private var threadFacts: ThreadChatFacts.Strip {
        let bot = session.activeBot
        let room = session.activeRoom
        let threadId = session.activeThreadId ?? ""
        let task = bot.flatMap { ThreadChatFacts.task(in: $0.tasks, threadId: threadId) }
            ?? room.flatMap { ThreadChatFacts.task(in: $0.tasks, threadId: threadId) }
        let selection = bot.flatMap { BotConversationModelSelection.selection(for: $0, inThread: threadId) }
        let engine = selection.flatMap { selection in
            session.instanceDriverKinds[selection.instanceId].map {
                ProviderMarkRouting.displayName(for: $0, model: selection.model)
            }
        }
        let streaming = !(session.activeStreamingText ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let busy = !session.isViewingOtherThread && (
            bot?.busy == true || room?.isWorking == true || session.hasActiveTurnOnScreen
        )
        let status = (streaming || !session.isViewingOtherThread)
            ? ThreadChatFacts.turnLabel(streaming: streaming, busy: busy)
            : nil
        let started = ThreadChatFacts.startedDate(of: task)?.formatted(date: .abbreviated, time: .shortened)
        return ThreadChatFacts.make(
            status: status,
            model: selection?.model,
            engine: engine,
            task: task,
            startedText: started
        )
    }
}

struct MacMessageBubbleView: View {
    let message: Message
    var speakerName: String? = nil
    let renderedBlocks: [MacRenderedMarkdownBlock]
    var compactSettled = false
    var onQuoteInReply: ((String) -> Void)?

    var isUser: Bool {
        message.role == .user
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
        HStack(alignment: .top, spacing: 12) {
            if isUser {
                Spacer(minLength: 48)
            } else {
                Image(systemName: "cpu")
                    .frame(width: 28, height: 28)
                    .background(Color.accentColor.opacity(0.12))
                    .clipShape(Circle())
            }

            VStack(alignment: isUser ? .trailing : .leading, spacing: 4) {
                Text(messageCaption)
                    .font(.caption)
                    .foregroundColor(.secondary)

                MarkdownText(renderedBlocks: renderedBlocks)
                    .textSelection(.enabled)
                    .padding(12)
                    .background(isUser ? Color.accentColor.opacity(0.15) : Color(NSColor.controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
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
                            case .copyCodeBlock(let code, _):
                                Button("Copy Code Block") {
                                    copyToPasteboard(code)
                                }
                            case .quoteInReply(_):
                                Button("Quote in Reply") {
                                    onQuoteInReply?(raw)
                                }
                            }
                        }
                    }
            }

            if isUser {
                Image(systemName: "person.crop.circle.fill")
                    .resizable()
                    .frame(width: 28, height: 28)
                    .foregroundColor(.secondary)
            } else {
                Spacer(minLength: 48)
            }
        }
    }

    private var messageCaption: String {
        let duration: String? = {
            guard let ms = message.tool?.durationMs, ms > 0 else { return nil }
            return ThreadChatFacts.formatDuration(Double(ms))
        }()
        let time = message.at > 0 ? message.date.formatted(date: .omitted, time: .shortened) : nil
        return ThreadChatFacts.messageCaption(
            role: message.role,
            speakerName: speakerName,
            time: time,
            toolName: message.tool?.name,
            toolDuration: duration
        )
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
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "cpu")
                .frame(width: 28, height: 28)
                .background(Color.accentColor.opacity(0.12))
                .clipShape(Circle())

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(botName)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    ProgressView()
                        .scaleEffect(0.6)
                }

                MarkdownText(renderedBlocks: renderedBlocks)
                    .textSelection(.enabled)
                    .padding(12)
                    .background(Color(NSColor.controlBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }

            Spacer(minLength: 48)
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
        .padding(10)
        .background(Color.purple.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

struct MacComposerBar: View {
    @EnvironmentObject private var session: MacSession
    @Binding var inputText: String
    @FocusState private var isComposerFocused: Bool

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
                    }
                }
                .padding(.horizontal, 12)
            }

            HStack(alignment: .bottom, spacing: 8) {
                TextEditor(text: $inputText)
                    .font(.body)
                    .frame(minHeight: 38, maxHeight: 120)
                    .padding(6)
                    .background(Color(NSColor.textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.2), lineWidth: 1)
                    )
                    .focused($isComposerFocused)
                    .onChange(of: session.composerFocusToken) { _, _ in
                        isComposerFocused = true
                    }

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
                            .foregroundColor(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .secondary : .accentColor)
                    }
                    .buttonStyle(.plain)
                    .disabled(inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !session.canSubmitMessage)
                    .keyboardShortcut(.return, modifiers: [.command])
                    .accessibilityLabel("Send Message")
                    .help("Send turn (⌘Return)")
                }
            }
            .padding(12)
        }
        .background(Color(NSColor.windowBackgroundColor))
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
