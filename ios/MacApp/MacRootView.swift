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

                if session.sideConversation != nil {
                    MacSideQuestionView()
                        .frame(minWidth: 280, idealWidth: 340)
                }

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
        .sheet(isPresented: $session.isPresentingRoutines) {
            MacRoutinesView()
        }
        .sheet(isPresented: $session.isPresentingResourceTriggers) {
            MacResourceTriggersView()
        }
        .sheet(isPresented: $session.isPresentingWebhooks) {
            MacWebhooksView()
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
                    detailText: statusPillDetail
                )
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Reconnect", systemImage: "arrow.clockwise", action: session.reconnect)
                    .labelStyle(.iconOnly)
                    .help("Refresh the connection to the fleet shown in this window")
            }
        }
    }

    private var statusPillDetail: String? {
        guard session.status.isConnected else { return session.status.displayText }
        let servers = session.servers
        guard let id = servers.connectedRecordID,
              let host = servers.hosts.first(where: { $0.id == id }) else { return nil }
        return "Chats From \(host.name)"
    }
}

struct MacStatusPillView: View {
    let kind: MacStatusPillKind
    var detailText: String? = nil

    var body: some View {
        HStack(spacing: 6) {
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
        .help(helpText)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(kind.accessibilityLabel(detailText: detailText))
    }

    private var helpText: String {
        let label = detailText ?? kind.label
        guard kind == .connected else { return label }
        return "\(label).\u{00A0} To manage bot execution, go to Settings › Servers › \(PlacementModeAvailability.sectionTitle)."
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
                if session.sidebarGroups.isEmpty {
                    Section("Bots") {
                        Text("No bots loaded")
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .padding(.vertical, 8)
                    }
                }

                // The groups are the shared ones:  the phone and the desktop
                // app put bots and rooms in sections too, and the rules that
                // decide it live in CompanionCore, so every surface agrees.
                ForEach(session.sidebarGroups) { group in
                    Section {
                        ForEach(group.bots) { bot in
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
                        ForEach(group.rooms) { room in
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
                            .contextMenu {
                                MacRoomMenuActions(room: room)
                            }
                        }
                    } header: {
                        MacSectionHeader(group: group)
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
        Button(bot.pinned == true ? "Unpin" : "Pin", systemImage: "pin") {
            Task {
                await session.organizeBot(
                    bot,
                    .pin(bot.pinned != true),
                    notice: bot.pinned == true ? "Unpinned \(bot.name)." : "Pinned \(bot.name)."
                )
            }
        }
        .help(bot.pinned == true ? "Unpin this bot" : "Keep this bot at the top")
        chiefItem
        Button("Mark As Unread", systemImage: "circlebadge") {
            Task { await session.organizeBot(bot, .markUnread, notice: "Marked \(bot.name) unread.") }
        }
        .help("Show an unread badge for this bot")
        sectionItem
        Divider()
        archiveItem
        Divider()
        Button(role: .destructive, action: { session.confirmDeleteBot(bot) }) {
            Label("Delete Bot…", systemImage: "trash")
        }
        .help("Review the permanent deletion of this bot")
    }

    /// Removing the role is always allowed.  Making a bot Chief of Staff
    /// needs an engine that can coordinate the others;  when it cannot, the
    /// item stays, off, with the reason under it.
    @ViewBuilder
    private var chiefItem: some View {
        if bot.chiefOfStaff == true {
            Button("Remove Chief Of Staff", systemImage: "crown") {
                Task {
                    await session.organizeBot(
                        bot,
                        .chiefOfStaff(false),
                        notice: "Took \(bot.name) off as Chief of Staff."
                    )
                }
            }
        } else if let reason = BotOrganize.makeChiefBlockReason(for: bot, instances: session.modelInstances) {
            Button("Make Chief Of Staff", systemImage: "crown") {}
                .disabled(true)
                .accessibilityHint(reason)
        } else {
            Button("Make Chief Of Staff", systemImage: "crown") {
                Task {
                    await session.organizeBot(
                        bot,
                        .chiefOfStaff(true),
                        notice: "Made \(bot.name) Chief of Staff."
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var archiveItem: some View {
        if let reason = BotOrganize.archiveBlockReason(for: bot, among: session.state.bots) {
            Button("Archive", systemImage: "archivebox") {}
                .disabled(true)
                .accessibilityHint(reason)
        } else {
            Button("Archive", systemImage: "archivebox") {
                Task { await session.organizeBot(bot, .archive, notice: "Archived \(bot.name).") }
            }
        }
    }

    /// The sections the roster already has, so the list is the one the phone
    /// and the desktop app show.
    private var sectionItem: some View {
        let current = BotOrganize.normalizedSection(bot.section)
        return Menu {
            Button("No Section") {
                Task {
                    await session.organizeBot(
                        bot,
                        .moveToSection(nil),
                        notice: "Took \(bot.name) out of its section."
                    )
                }
            }
            .disabled(current == nil)
            ForEach(session.sidebarSectionNames, id: \.self) { name in
                Button(name) {
                    Task {
                        await session.organizeBot(
                            bot,
                            .moveToSection(name),
                            notice: "Moved \(bot.name) to \(name)."
                        )
                    }
                }
                .disabled(current == name)
            }
        } label: {
            Label("Move To Section", systemImage: "folder")
        }
    }
}

/// What one conversation in the thread column offers.  Archiving
/// puts a conversation away from the active list and never stops it; a
/// thread that is running right now refuses, and the harness says so in
/// its own words.
struct MacThreadMenuActions: View {
    @EnvironmentObject private var session: MacSession
    let bot: Bot
    let threadId: String
    let title: String
    let archived: Bool

    var body: some View {
        if archived {
            Button("Unarchive", systemImage: "archivebox.fill") {
                Task {
                    await session.archiveThread(
                        bot: bot,
                        threadId: threadId,
                        archived: false,
                        notice: "Unarchived \(title)."
                    )
                }
            }
            .help("Bring this conversation back into the list")
        } else {
            Button("Archive", systemImage: "archivebox") {
                Task {
                    await session.archiveThread(
                        bot: bot,
                        threadId: threadId,
                        archived: true,
                        notice: "Archived \(title)."
                    )
                }
            }
            .help("Hide this conversation from the list")
        }
    }
}

/// A room's section, and nothing else:  a room cannot be pinned or archived.
struct MacRoomMenuActions: View {
    @EnvironmentObject private var session: MacSession
    let room: Room

    var body: some View {
        let current = BotOrganize.normalizedSection(room.section)
        Menu {
            Button("No Section") {
                Task {
                    await session.organizeRoom(
                        room,
                        section: nil,
                        notice: "Took \(room.name) out of its section."
                    )
                }
            }
            .disabled(current == nil)
            ForEach(session.sidebarSectionNames, id: \.self) { name in
                Button(name) {
                    Task {
                        await session.organizeRoom(
                            room,
                            section: name,
                            notice: "Moved \(room.name) to \(name)."
                        )
                    }
                }
                .disabled(current == name)
            }
        } label: {
            Label("Move To Section", systemImage: "folder")
        }
    }
}

/// The name of a section, and the one thing a person can do to it here:  move
/// it up or down the list.  The order belongs to the harness, so the phone
/// follows the same one.
struct MacSectionHeader: View {
    @EnvironmentObject private var session: MacSession
    let group: MacSidebarGroup

    var body: some View {
        HStack {
            Text(group.title)
            Spacer()
            if group.id.hasPrefix("section:") {
                Menu {
                    Button("Move Up", systemImage: "arrow.up") {
                        Task { await session.moveSidebarSection(group.title, up: true) }
                    }
                    Button("Move Down", systemImage: "arrow.down") {
                        Task { await session.moveSidebarSection(group.title, up: false) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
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
                        if session.activeMainThreadId != nil, session.archivedMainThread == nil {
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
                            .contextMenu {
                                if session.canArchiveThreads, let bot = session.activeBot {
                                    MacThreadMenuActions(
                                        bot: bot,
                                        threadId: bot.threadId,
                                        title: "Main Thread",
                                        archived: session.isMainThreadArchived
                                    )
                                }
                            }
                        } else if session.activeMainThreadId == nil {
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
                        // without moving the bot's active one (BF-2727), and
                        // an archived one is not here: it is under Archived,
                        // unless it is the conversation on screen (BF-2769).
                        ForEach(session.activeThreads, id: \.threadId) { task in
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
                            .contextMenu {
                                if session.canArchiveThreads, let bot = session.activeBot {
                                    MacThreadMenuActions(
                                        bot: bot,
                                        threadId: task.threadId,
                                        title: MacThreadList.title(task),
                                        archived: task.archivedAt != nil
                                    )
                                }
                            }
                        }
                    }

                    // The conversations the person put away: they keep
                    // working, and only the list changed (BF-2769).
                    if !session.archivedThreads.isEmpty || session.archivedMainThread != nil {
                        Section("Archived") {
                            if let main = session.archivedMainThread {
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
                                .contextMenu {
                                    if session.canArchiveThreads, let bot = session.activeBot {
                                        MacThreadMenuActions(
                                            bot: bot,
                                            threadId: main.threadId,
                                            title: "Main Thread",
                                            archived: true
                                        )
                                    }
                                }
                            }
                            ForEach(session.archivedThreads, id: \.threadId) { task in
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
                                .contextMenu {
                                    if session.canArchiveThreads, let bot = session.activeBot {
                                        MacThreadMenuActions(
                                            bot: bot,
                                            threadId: task.threadId,
                                            title: MacThreadList.title(task),
                                            archived: true
                                        )
                                    }
                                }
                            }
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

/// The queued lines of the conversation on screen.
///
/// A busy bot holds a message in its queue until its turn ends, and the
/// window shows that queue here so the message can be steered, edited or
/// taken back.
struct MacQueuedSendsView: View {
    @EnvironmentObject private var session: MacSession

    private var sends: [QueuedSend] { session.onScreenQueuedSends }

    var body: some View {
        if sends.isEmpty == false {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(sends, id: \.queueId) { entry in
                    MacQueuedSendRow(entry: entry)
                }
            }
        }
    }
}

/// One queued line, with the three labeled actions a queued line offers.
///
/// Labeled actions, not bare glyphs: three 28pt icons in a row were easy to
/// mis-tap, and "Steer" beside "Cancel" says which one ends the wait. The
/// order is Steer, Edit, Cancel -- Edit sits in the middle so neither
/// neighbour reads as its default, and the accessibility labels stay the ones
/// the screen readers already use.
struct MacQueuedSendRow: View {
    @EnvironmentObject private var session: MacSession
    let entry: QueuedSend

    private var isBot: Bool {
        guard let target = session.composerTarget else { return false }
        if case .bot = target.destination { return true }
        return false
    }

    private var actions: MacQueuedSendActionContext {
        MacQueuedSendActionContext(
            isBot: isBot,
            hasHarness: session.canActOnQueuedSends
        )
    }

    var body: some View {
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
                .accessibilityLabel("Waiting in this conversation: \(entry.text)")

            ForEach(actions.availableActions, id: \.rawValue) { action in
                Button(action.title) {
                    let session = session
                    let entry = entry
                    Task { await MacQueuedSendRow.run(action, session: session, entry: entry) }
                }
                .buttonStyle(.plain)
                .font(.caption)
                .help(action.help)
                .accessibilityLabel(action.accessibilityLabel)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private static func run(
        _ action: MacQueuedSendAction,
        session: MacSession,
        entry: QueuedSend
    ) async {
        guard let target = session.composerTarget else { return }
        switch action {
        case .steer:
            await session.steerQueuedSend(target: target)
        case .edit:
            await session.editQueuedSend(entry, target: target)
        case .cancel:
            await session.cancelQueuedSend(entry.queueId, target: target)
        }
    }
}

// MARK: - Detail Chat View

struct MacDetailChatView: View {
    @EnvironmentObject private var session: MacSession
    @Binding var inputText: String
    @State private var findTarget: MacSession.ComposerTarget?
    @State private var findRequest: UUID?
    @State private var previousFocus: MacConversationInput?
    @FocusState private var inputFocus: MacConversationInput?

    private var visibleFindTarget: MacSession.ComposerTarget? {
        guard session.canFindConversation, findTarget == session.composerTarget else { return nil }
        return findTarget
    }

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
                ZStack {
                    MacConversationTranscriptView(threadId: threadId, inputText: $inputText)
                        .opacity(visibleFindTarget == nil ? 1 : 0)
                        .allowsHitTesting(visibleFindTarget == nil)
                        .accessibilityHidden(visibleFindTarget != nil)
                    if let target = visibleFindTarget {
                        MacConversationFindView(target: target, focusRequest: findRequest, inputFocus: $inputFocus) {
                            closeFind(restoreFocus: true)
                        }
                    }
                }
                .id(session.composerTarget)

                if let card = session.visibleNativePresetCard {
                    Divider()
                    MacNativePresetQuestionCard(question: card.question) { choice in
                        await session.answerNativePreset(choice, for: card)
                    }
                    .id(card.question.id)
                }

                Divider()

                factsStrip

                if let conversationError = session.conversationActionErrorMessage {
                    Text(conversationError)
                        .font(.caption)
                        .foregroundColor(.red)
                        .lineLimit(3)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 6)
                        .accessibilityLabel("Conversation action failed: \(conversationError)")
                }

                if let task = session.viewedThread {
                    // This conversation keeps its own transcript and send route.
                    MacViewingThreadBanner(task: task)
                    MacQueuedSendsView()
                    if session.isViewingNativeThread
                        || session.viewedThreadSendRoute == .perContext
                        || session.viewedThreadSendRoute == .switchThenSend {
                        MacComposerBar(inputText: $inputText, inputFocus: $inputFocus)
                    }
                } else {
                    if let bot = session.activeBot, session.activeRoom == nil {
                        MacContextMeterStrip(bot: bot, threadId: bot.threadId)
                    }

                    MacQueuedSendsView()
                    MacComposerBar(inputText: $inputText, inputFocus: $inputFocus)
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
        .focusedSceneValue(\.findConversation, session.canFindConversation ? requestFind : nil)
        .onChange(of: session.composerTarget) { _, _ in closeFind(restoreFocus: false) }
        .onChange(of: session.status.isConnected) { _, connected in
            if !connected { closeFind(restoreFocus: false) }
        }
    }

    private func requestFind() {
        guard session.canFindConversation, let target = session.composerTarget else { return }
        if findTarget != target { previousFocus = inputFocus }
        findTarget = target
        findRequest = UUID()
    }

    private func closeFind(restoreFocus: Bool) {
        guard findTarget != nil else { return }
        if inputFocus == .find { inputFocus = restoreFocus ? previousFocus : nil }
        findTarget = nil
        previousFocus = nil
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
            Spacer()
            Button("Find In Conversation", systemImage: "magnifyingglass", action: requestFind)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(!session.canFindConversation)
                .help("Find In Conversation (⌘F)")
        }
        .frame(maxWidth: 760, alignment: .leading)
        .padding(.horizontal, 22)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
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
    let threadId: String
    let senderName: String
    var speakerName: String? = nil
    let renderedBlocks: [MacRenderedMarkdownBlock]
    var compactSettled = false
    var onQuoteInReply: ((String) -> Void)?
    /// The message's words without the attachment tags,  so the copy and
    /// the quote carry the sentence and not the file markers.
    var displayText: String? = nil
    /// The pictures the message attached.
    var attachedImages: [String] = []
    /// The files the message attached.
    var attachedFiles: [String] = []
    /// What this message offers, when the window is talking to a harness
    /// that accepts writes.  Nil leaves the bubble with the three text
    /// actions it always had.
    var actionContext: MacConversationActionContext?
    /// Runs one conversation action against the harness.
    var onConversationAction: ((MacConversationAction) -> Void)?

    @State private var editRequest: MacMessageEditRequest?

    private var isUser: Bool {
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
                .sheet(item: $editRequest) { request in
                    MacMessageEditSheet(
                        originalText: request.text,
                        onSave: { text in
                            editRequest = nil
                            onConversationAction?(.editMessage(text: text))
                        },
                        onCancel: {
                            editRequest = nil
                        }
                    )
                }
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

            VStack(alignment: isUser ? .trailing : .leading, spacing: 4) {
                Text(messageCaption)
                    .font(.caption)
                    .accessibilityElement(children: .combine)

                messageContent
                    .textSelection(.enabled)
                    .padding(.horizontal, isUser ? 11 : 13)
                    .padding(.vertical, isUser ? 6 : 10)
                    .background(
                        isUser ? Color.accentColor.opacity(0.13) : Color(nsColor: .controlBackgroundColor),
                        in: RoundedRectangle(cornerRadius: isUser ? 10 : 12)
                    )
                    .contextMenu {
                        let raw = shownText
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
                        if let actionContext {
                            MacConversationActionMenu.items(
                                context: actionContext,
                                onEdit: {
                                    editRequest = MacMessageEditRequest(
                                        id: message.id,
                                        text: message.text ?? ""
                                    )
                                },
                                onAction: { action in
                                    onConversationAction?(action)
                                }
                            )
                        }
                    }
                if let clips = message.audio, !clips.isEmpty {
                    MacVoiceClipRow(threadId: threadId, messageId: message.id, clips: clips)
                        .padding(.horizontal, isUser ? 11 : 13)
                }
                if let actionContext {
                    MacReactionChipsRow(groups: actionContext.reactionGroups) { emoji in
                        onConversationAction?(.toggleReaction(emoji: emoji))
                    }
                    if let position = actionContext.versionPosition {
                        MacVersionSwitcher(
                            index: position.index,
                            total: position.total,
                            canGoBack: actionContext.canSwitchToPreviousVersion,
                            canGoForward: actionContext.canSwitchToNextVersion
                        ) {
                            if let target = actionContext.previousVersionTarget {
                                onConversationAction?(.previousVersion(messageId: target.id))
                            }
                        } onNext: {
                            if let target = actionContext.nextVersionTarget {
                                onConversationAction?(.nextVersion(messageId: target.id))
                            }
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
                MacTranscriptCardView(card: card, threadId: threadId, messageId: message.id)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                MarkdownText(renderedBlocks: renderedBlocks)
                ForEach(Array(attachedImages.enumerated()), id: \.offset) { _, path in
                    MacAttachedImageView(path: path)
                }
                ForEach(Array(attachedFiles.enumerated()), id: \.offset) { _, path in
                    Label(ChatAttachments.attachmentBasename(path), systemImage: "doc")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// The words of this message,  without the markers that name the files
    /// it carried.
    private var shownText: String {
        displayText ?? message.text ?? ""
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
    let inputFocus: FocusState<MacConversationInput?>.Binding

    private var canSend: Bool {
        session.canSubmitMessage && !emptySideQuestion && (
            !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !session.pendingAttachments.isEmpty
        )
    }

    /// The question a `/btw ` line carries, when the window can ask one.
    private var sideQuestion: String? {
        guard session.canAskSideQuestion else { return nil }
        return SideQuestionCommand.question(in: inputText)
    }

    /// A `/btw` line with no question in it.  The command is recognised, so
    /// the line must not go out as a message, and the caption says what is missing.
    private var emptySideQuestion: Bool {
        guard session.canAskSideQuestion, sideQuestion == nil else { return false }
        return inputText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == SideQuestionCommand.word
    }

    private var sendLabel: String {
        if sideQuestion != nil { return "Ask Side Question" }
        if session.hasActiveTurnOnScreen, session.viewedThread == nil, session.activeRoom == nil {
            return session.busySendMode == .steer ? "Steer Turn" : "Queue Message"
        }
        return "Send Message"
    }

    private var sendHelp: String {
        if !session.status.isConnected { return "Reconnect to send messages" }
        if !session.canSubmitMessage { return "Wait for the current send or turn to finish" }
        if emptySideQuestion { return "Add a question after /btw" }
        if sideQuestion != nil { return "Ask Side Question (⌘Return)" }
        if session.hasActiveTurnOnScreen, session.viewedThread == nil, session.activeRoom == nil {
            return session.busySendMode == .steer
                ? "Steer current turn (⌘Return; right-click to Queue)"
                : "Queue message for next turn (⌘Return; right-click to Steer Now)"
        }
        return "Send message (⌘Return)"
    }

    private func submitComposer(busyDelivery: BusySendMode? = nil) {
        guard let target = session.composerTarget else { return }
        let text = inputText
        if let question = sideQuestion {
            Task {
                let asked = await session.askSideQuestion(question, to: target)
                if asked, session.composerTarget == target, inputText == text {
                    inputText = ""
                }
            }
            return
        }
        Task {
            let sent = await session.sendMessage(text, to: target, busyDelivery: busyDelivery)
            if sent, session.composerTarget == target, inputText == text {
                inputText = ""
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let routeBanner = session.voiceRouteBanner {
                Text(routeBanner)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
            }

            if session.isAskingSideQuestion, session.sideConversation == nil {
                Text("Asking beside the conversation…")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
            }

            if emptySideQuestion {
                Text("Add a question after /btw to ask beside the conversation.")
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

            if let attachmentError = session.attachmentErrorMessage {
                Text(attachmentError)
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(.horizontal, 12)
            }

            MacPendingAttachmentStrip()

            HStack(alignment: .bottom, spacing: 9) {
                MacAttachButton()

                composerInput

                let voiceState = session.voiceState
                let dictationAction = Self.microphoneActionLabel(for: voiceState)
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
                .accessibilityLabel(dictationAction)
                .accessibilityValue(voiceState == .idle ? "" : voiceState.accessibilityLabel)
                .help(dictationAction)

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
                }

                Button(action: { submitComposer() }) {
                    Image(systemName: "arrow.up.circle.fill")
                        .resizable()
                        .frame(width: 28, height: 28)
                        .foregroundStyle(canSend ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: [.command])
                .contextMenu {
                    if canSend, session.canActOnQueuedSends, session.activeRoom == nil {
                        if session.viewedThread == nil {
                            Button {
                                submitComposer(busyDelivery: .steer)
                            } label: {
                                Label("Steer Now", systemImage: "bolt.fill")
                            }
                        }
                        Button {
                            submitComposer(busyDelivery: .queue)
                        } label: {
                            Label("Queue Message", systemImage: "clock")
                        }
                    }
                }
                .accessibilityLabel(sendLabel)
                .help(sendHelp)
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
                        .focused(inputFocus, equals: .composer)
                        .onChange(of: session.composerFocusToken) { _, _ in
                            inputFocus.wrappedValue = .composer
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
                    .strokeBorder(inputFocus.wrappedValue == .composer ? Color.accentColor : Color.secondary.opacity(0.25))
                    .allowsHitTesting(false)
            }
            .modifier(MacAttachmentDropTarget())
    }

    private static func microphoneActionLabel(for state: MacVoiceCaptureState) -> String {
        switch state {
        case .idle: return "Dictate Message"
        case .starting: return "Cancel Dictation"
        case .recording: return "Stop Dictation"
        case .paused: return "Restart Dictation"
        case .failed: return "Retry Dictation"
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
