// The roster.
//
// Messages-shaped: a glass header, collapsible room, bot, and Bot Chats
// sections.  Bot-to-bot DMs stay out of user rooms, matching the Mac sidebar.
// Unread dots in each bot's own colour at the left edge,
// and a glass bar floating at the bottom. The bar's pill is Updates — only
// the chats that need you, are working, or have something you have not
// read — beside round search and new-bot buttons. Everything scrolls under
// the glass, which is the whole point of the glass.
import SwiftUI
import CompanionCore

struct ChatListView: View {
    @EnvironmentObject private var session: Session
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var query = ""
    /// Driven so that making a bot can open it. Value-based navigation alone
    /// cannot push without a tap, and a new bot appearing silently at the
    /// bottom of the roster is a poor answer to pressing +.
    @State private var path = NavigationPath()
    /// iPad split view selection. Phone keeps `path` and a pushed ChatView.
    @State private var selectedChat: Chat?
    @State private var searchResponse: (request: SearchRequest, hits: [SearchHit])?
    @State private var searchExecution: UUID?
    @State private var searchingRequest: SearchRequest?
    @State private var openingSearchHit: Task<Void, Never>?
    @State private var searchContext: Session.SearchLanding?
    @State private var searchOpen = false
    @State private var showingUpdates = false
    @State private var showingNewGroup = false
    @State private var showingCompose = false
    @AppStorage("companion.chats.roomsExpanded") private var roomsExpanded = true
    @AppStorage("companion.chats.botsExpanded") private var botsExpanded = true
    /// Mac Bot Chats is default-collapsed.  Same first-open on the phone.
    @AppStorage("companion.chats.botChatsExpanded") private var botChatsExpanded = false
    @AppStorage("companion.chats.collapsedSections") private var collapsedSectionsStr = ""
    @FocusState private var searchFocused: Bool
    /// Drives the live-session "Open BotFleet on Mac" header control.
    @State private var isOpeningMacApp = false
    /// Raising the desktop is a physical action on a computer the person is
    /// not holding, so it is confirmed before it is sent.
    @State private var confirmingOpenMacApp = false
    /// The chat a long-press asked to delete, while its confirmation is up.
    @State private var pendingDelete: Chat?
    /// The chat Move To Section is choosing a section for.
    @State private var sectionTarget: Chat?
    @State private var showingArchived = false
#if DEBUG
    // Keep launch previews on the same value-based stack as chat. A second
    // Boolean navigation binding can re-enter presentation during first layout.
    private enum PreviewDestination: Hashable { case settings, connection }
    @State private var openedPreview = false
#endif

    /// Room for the floating bar, so the last row can scroll clear of it.
    private static let barClearance: CGFloat = 96

    /// Regular width (iPad, some landscape) gets a sidebar + detail. Compact
    /// (phone, Slide Over) keeps the existing stack so phone layout is unchanged.
    private var usesSplitView: Bool { sizeClass == .regular }

    /// True while the SSE stream is live — keys the instance-map warm so a
    /// reconnect after backgrounding refreshes newly added providers.
    private var sessionIsLive: Bool {
        if case .live = session.status { return true }
        return false
    }

    private struct SearchRequest: Hashable {
        let query: String
        let route: Session.SearchRoute?
    }

    private var searchRequest: SearchRequest {
        SearchRequest(query: query.trimmingCharacters(in: .whitespacesAndNewlines), route: session.searchRoute)
    }

    private var searchHits: [SearchHit] {
        guard let searchResponse, searchResponse.request == searchRequest,
              let route = searchResponse.request.route else { return [] }
        return searchResponse.hits.filter { session.canDisplaySearchHit($0, on: route) }
    }

    private var searching: Bool { searchingRequest == searchRequest }

    var body: some View {
        Group {
            if usesSplitView {
                NavigationSplitView {
                    NavigationStack {
                        roster
                    }
                    .navigationSplitViewColumnWidth(min: 280, ideal: 360, max: 480)
                } detail: {
                    NavigationStack {
                        if let selectedChat {
                            ChatView(chat: selectedChat)
                                .id(selectedChat.id)
                        } else {
                            ContentUnavailableView(
                                "Select a chat",
                                systemImage: "bubble.left.and.bubble.right",
                                description: Text("Pick a bot or \(roomTerms.singular.lowercased()) from the sidebar.")
                            )
                        }
                    }
                }
            } else {
                NavigationStack(path: $path) {
                    roster
                        .navigationDestination(for: Chat.self) { ChatView(chat: $0) }
#if DEBUG
                        .navigationDestination(for: PreviewDestination.self) { destination in
                            switch destination {
                            case .settings: SettingsView()
                            case .connection: ConnectionSecurityView()
                            }
                        }
#endif
                }
            }
        }
        // Same AX5 ceiling as the transcript (ChatView.swift): a roster row
        // that stops growing at AX3 is unreadable at the sizes those readers
        // chose.  Rows reflow; they do not truncate.
        .dynamicTypeSize(...DynamicTypeSize.accessibility5)
        .onAppear { migrateLegacyCollapsedSections() }
        .onChange(of: session.transcriptPairingID) { previous, _ in
            guard previous != nil else { return }
            path = NavigationPath()
            selectedChat = nil
        }
        .onChange(of: session.notificationChat) { _, chat in
            guard chat != nil, let chat = session.consumeNotificationChat() else { return }
            open(chat)
        }
        .task {
            if let chat = session.consumeNotificationChat() {
                open(chat)
            }
        }
#if DEBUG
        // `-store-preview -open-first`: land on the first chat, for the
        // screenshot harness and for looking at the chat screen without
        // a pairing.
        .task {
            let arguments = ProcessInfo.processInfo.arguments
            guard arguments.contains("-store-preview"), !openedPreview, path.isEmpty else { return }
            openedPreview = true
            if !usesSplitView && arguments.contains("-open-connection-security") {
                path.append(PreviewDestination.connection)
            } else if !usesSplitView && arguments.contains("-open-settings") {
                path.append(PreviewDestination.settings)
            } else if arguments.contains("-open-first"), let first = chats.first {
                open(first.chat)
            }
        }
#endif
        .task { _ = await session.configStatus() }
        // Hydration carries one message per thread; backfill the stub
        // threads so pending-approval derivation (Approvals, the list's
        // waiting markers) sees cards that are not a thread's newest
        // message. Reconnects and pairing changes each get their own backfill.
        .task(id: sessionIsLive ? session.transcriptPairingID : nil) {
            guard sessionIsLive else { return }
            await session.backfillStubThreads()
        }
        // Warms `session.instanceDriverKinds` before any chat is opened, so
        // the chat header's provider mark resolves synchronously instead of
        // firing a network call per render. Quiet path — offline/cancel must
        // not surface as the global action-error alert. Keyed on live so a
        // foreground reconnect refreshes the map after providers change.
        .task(id: sessionIsLive) {
            guard sessionIsLive else { return }
            await session.warmInstanceDriverKinds()
        }
        .sheet(isPresented: $showingUpdates) {
            UpdatesSheet { chat in
                showingUpdates = false
                open(chat)
            }
        }
        .sheet(isPresented: $showingNewGroup) {
            NewGroupSheet { room in
                showingNewGroup = false
                open(Chat.room(room))
            }
        }
        .confirmationDialog("New", isPresented: $showingCompose, titleVisibility: .visible) {
            Button(session.config?.newPrimaryLabel ?? "New Bot") {
                Task {
                    if let bot = await session.createBot() { open(Chat.bot(bot)) }
                }
            }
            Button(roomTerms.newLabel) {
                showingNewGroup = true
            }
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog(
            "Open BotFleet on Mac?",
            isPresented: $confirmingOpenMacApp,
            titleVisibility: .visible
        ) {
            Button("Open BotFleet") {
                Task { await openMacApp() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(openMacConfirmationMessage(session.connection?.name))
        }
        .modifier(rosterManagement)
        .onChange(of: searchRequest) { previous, current in
            cancelSearchOpening()
            if previous.route != current.route { searchContext = nil }
        }
        .onChange(of: path.count) { _, _ in cancelSearchOpening() }
        .onChange(of: searchContext.map { session.canPresentSearchLanding($0) }) { _, canPresent in
            if canPresent == false { searchContext = nil }
        }
        .sheet(item: $searchContext) { landing in
            if session.canPresentSearchLanding(landing) { SearchTranscriptContext(landing: landing) }
        }
        .task(id: searchRequest) {
            guard !Task.isCancelled else { return }
            let request = searchRequest
            let execution = UUID()
            searchExecution = execution
            searchResponse = nil
            searchingRequest = nil
            guard request.query.count >= 2, let route = request.route else { return }
            searchingRequest = request
            defer {
                if searchExecution == execution { searchingRequest = nil }
            }
            do {
                try await Task.sleep(for: .milliseconds(250))
                guard searchRequest == request, searchExecution == execution else { return }
                let hits = try await session.search(request.query, on: route)
                guard !Task.isCancelled, searchRequest == request, searchExecution == execution else { return }
                searchResponse = (request, hits)
            } catch {
                if searchRequest == request, searchExecution == execution { session.recordActionError(error) }
            }
        }
    }

    private func open(_ chat: Chat) {
        cancelSearchOpening()
        if usesSplitView {
            selectedChat = chat
        } else {
            path.append(chat)
        }
    }

    private func cancelSearchOpening() {
        openingSearchHit?.cancel()
        openingSearchHit = nil
    }

    private func open(_ hit: SearchHit, from request: SearchRequest) {
        guard searchRequest == request, let route = request.route else { return }
        cancelSearchOpening()
        openingSearchHit = Task {
            do {
                let landing = try await session.loadSearchHit(hit, on: route)
                guard !Task.isCancelled, searchRequest == request,
                      session.canPresentSearchLanding(landing) else { return }
                openingSearchHit = nil
                // A split-view chat may have a draft in its mounted composer.
                if (!usesSplitView || selectedChat == nil), let chat = session.openSearchHitInActiveChat(landing) {
                    open(chat)
                } else {
                    searchContext = landing
                }
            } catch {
                if !Task.isCancelled, searchRequest == request { session.recordActionError(error) }
            }
        }
    }

    /// The roster column, shared by the phone stack and the iPad sidebar.
    private var roster: some View {
        GeometryReader { geo in
            let waiting = waitingChats
            // Whole-fleet work: build the summaries once per render, never
            // per row (BOTFLEET-3R).
            let all = orderedSummaries(session.state.chatSummaries)
            let roomRows = roomSummaries(in: all)
            let botRows = botSummaries(in: all)
            let botChatRows = botChatSummaries(in: all)
            let matches = chats(in: all)
            let showingBotChats = query.isEmpty && botChatsExpanded && !botChatRows.isEmpty
            VStack(spacing: 0) {
                header
                StatusBanner()

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if query.isEmpty {
                            sectionToggle(
                                title: roomTerms.plural,
                                count: roomRows.count,
                                expanded: $roomsExpanded
                            )
                            .padding(.top, 2)
                            if roomsExpanded {
                                ForEach(Array(roomRows.enumerated()), id: \.element.id) { index, summary in
                                    chatOpener(for: summary.chat) {
                                        ChatRow(
                                            chat: summary.chat,
                                            preview: summary.preview,
                                            at: summary.lastActivity,
                                            state: BotState.forChat(summary.chat, in: session.state),
                                            waiting: waiting.contains(summary.chat.id),
                                            last: index == roomRows.count - 1 && !botsExpanded && customSectionNames.isEmpty && !showingBotChats
                                        )
                                    }
                                }
                                Button {
                                    showingNewGroup = true
                                } label: {
                                    NewRoomRow(label: roomTerms.newLabel)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel(roomTerms.newLabel)
                            }

                            sectionToggle(
                                title: session.config?.primaryPlural ?? "Bots",
                                count: botRows.count,
                                expanded: $botsExpanded
                            )
                            .padding(.top, 14)
                        }

                        if !query.isEmpty, searching || !searchHits.isEmpty {
                            HStack {
                                sectionLabel("Messages")
                                Spacer()
                                if searching { ProgressView().controlSize(.small) }
                            }
                            .padding(.top, 10)
                            .padding(.bottom, 4)

                            let request = searchRequest
                            ForEach(searchHits, id: \.searchResultIdentity) { hit in
                                Button {
                                    open(hit, from: request)
                                } label: {
                                    SearchHitRow(hit: hit)
                                }
                                .buttonStyle(.plain)
                                .padding(.horizontal, 16)
                            }
                            sectionLabel("Chats")
                                .padding(.top, 14)
                                .padding(.bottom, 4)
                        }

                        let rows = query.isEmpty ? (botsExpanded ? botRows : []) : matches
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, summary in
                            chatOpener(for: summary.chat) {
                                ChatRow(
                                    chat: summary.chat,
                                    preview: summary.preview,
                                    at: summary.lastActivity,
                                    state: BotState.forChat(summary.chat, in: session.state),
                                    waiting: waiting.contains(summary.chat.id),
                                    last: index == rows.count - 1 && nestedTasks(for: summary.chat).isEmpty && (query.isEmpty ? customSectionNames.isEmpty && !showingBotChats : true),
                                    fill: fillLabel(for: summary.chat)
                                )
                            }
                            .modifier(BotDragModifier(
                                chat: summary.chat,
                                enabled: botDragEnabled,
                                onDrop: { dragged in
                                    Task { await session.dropBot(dragged, onto: summary.chat.id, inGroup: botIds(in: rows)) }
                                }
                            ))
                            if session.config?.allowsMultipleBotThreads == true {
                                ForEach(nestedTasks(for: summary.chat), id: \.threadId) { task in
                                    Button {
                                        Task { await openTask(task, in: summary.chat) }
                                    } label: {
                                        ThreadRow(task: task, active: summary.chat.threadId == task.threadId, viewed: session.state.viewingThreadId(forBotId: summary.chat.id) == task.threadId, fill: fillLabel(task: task, chat: summary.chat))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }

                        if query.isEmpty {
                            ForEach(customSectionNames, id: \.self) { section in
                                let sectionRows = summaries(forSection: section, in: all)
                                if !sectionRows.isEmpty {
                                    let isExpanded = sectionBinding(for: section)
                                    sectionToggle(
                                        title: section,
                                        count: sectionRows.count,
                                        expanded: isExpanded
                                    )
                                    .modifier(SectionDragModifier(
                                        name: section,
                                        enabled: query.isEmpty,
                                        onDrop: { dragged in
                                            Task { await session.dropSection(dragged, onto: section) }
                                        }
                                    ))
                                    .padding(.top, 14)

                                    if isExpanded.wrappedValue {
                                        ForEach(Array(sectionRows.enumerated()), id: \.element.id) { index, summary in
                                            chatOpener(for: summary.chat) {
                                                ChatRow(
                                                    chat: summary.chat,
                                                    preview: summary.preview,
                                                    at: summary.lastActivity,
                                    state: BotState.forChat(summary.chat, in: session.state),
                                    waiting: waiting.contains(summary.chat.id),
                                    last: index == sectionRows.count - 1 && nestedTasks(for: summary.chat).isEmpty && (section == customSectionNames.last ? !showingBotChats : false),
                                    fill: fillLabel(for: summary.chat)
                                                )
                                            }
                                            .modifier(BotDragModifier(
                                                chat: summary.chat,
                                                enabled: botDragEnabled,
                                                onDrop: { dragged in
                                                    Task { await session.dropBot(dragged, onto: summary.chat.id, inGroup: botIds(in: sectionRows)) }
                                                }
                                            ))
                                            if session.config?.allowsMultipleBotThreads == true {
                                                ForEach(nestedTasks(for: summary.chat), id: \.threadId) { task in
                                                    Button {
                                                        Task { await openTask(task, in: summary.chat) }
                                                    } label: {
                                                        ThreadRow(task: task, active: summary.chat.threadId == task.threadId, viewed: session.state.viewingThreadId(forBotId: summary.chat.id) == task.threadId, fill: fillLabel(task: task, chat: summary.chat))
                                                    }
                                                    .buttonStyle(.plain)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        if query.isEmpty, !botChatRows.isEmpty {
                            sectionToggle(
                                title: "Bot Chats",
                                count: botChatRows.count,
                                expanded: $botChatsExpanded
                            )
                            .padding(.top, 14)
                            if botChatsExpanded {
                                ForEach(Array(botChatRows.enumerated()), id: \.element.id) { index, summary in
                                    chatOpener(for: summary.chat) {
                                        ChatRow(
                                            chat: summary.chat,
                                            preview: summary.preview,
                                            at: summary.lastActivity,
                                            state: BotState.forChat(summary.chat, in: session.state),
                                            waiting: waiting.contains(summary.chat.id),
                                            last: index == botChatRows.count - 1,
                                            fill: fillLabel(for: summary.chat)
                                        )
                                    }
                                }
                            }
                        }

                        if query.isEmpty, archivedCount > 0 {
                            archivedFooter
                                .padding(.top, 14)
                        }
                    }
                    .padding(.bottom, Self.barClearance)
                }
                .refreshable { await session.refresh() }
                .overlay {
                    if !searching && (query.isEmpty
                        ? botRows.isEmpty && roomRows.isEmpty && botChatRows.isEmpty && searchHits.isEmpty
                        : matches.isEmpty && searchHits.isEmpty)
                    {
                        ContentUnavailableView(
                            query.isEmpty ? "No chats yet" : "Nothing matches",
                            systemImage: query.isEmpty ? "bubble.left.and.bubble.right" : "magnifyingglass",
                            description: Text(
                                query.isEmpty
                                    ? "Bots and \(roomTerms.plural.lowercased()) you create on your computer show up here."
                                    : "No chat matches \u{201C}\(query)\u{201D}."
                            )
                        )
                    }
                }
            }
            // top-aligned: the roster fills downward from the header
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .overlay(alignment: .bottom) { bottomBar }
            // a bot that stopped for you grows out of the island
            .overlay(alignment: .top) {
                NeedsYouIsland(
                    update: session.state.updates.first { $0.kind == .needsYou }
                ) { chat in open(chat) }
            }
        }
        .toolbar(.hidden, for: .navigationBar)
    }

    /// A roster row, with the long-press menu that manages it.  Bot-to-bot
    /// chats get no menu: the desktop keeps them out of user management too.
    @ViewBuilder
    private func chatOpener<Label: View>(for chat: Chat, @ViewBuilder label: () -> Label) -> some View {
        if chat.isBotToBot {
            plainOpener(for: chat, label: label)
        } else {
            plainOpener(for: chat, label: label)
                .contextMenu { rowMenu(for: chat) }
        }
    }

    @ViewBuilder
    private func plainOpener<Label: View>(for chat: Chat, @ViewBuilder label: () -> Label) -> some View {
        if usesSplitView {
            Button { open(chat) } label: { label() }
                .buttonStyle(.plain)
                .background(selectedChat == chat ? Color.primary.opacity(0.06) : Color.clear)
        } else {
            NavigationLink(value: chat) { label() }
                .buttonStyle(.plain)
        }
    }

    // MARK: - Header

    /// Title and connection status, with Settings on the right. The old
    /// green initial was identity of the paired computer but read as a
    /// tappable button, so it is gone.
    private var header: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Chats")
                    .font(.scaled(17, weight: .semibold, relativeTo: .body))
                    .foregroundStyle(Color.primary)
                Text(headerSubtitle)
                    .font(.scaled(13, relativeTo: .footnote))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            // Wake or unhide the Mac desktop app while connected.  Closing
            // every BotFleet window leaves the Electron process and sidecar
            // running, so the phone stays .live and the offline status banner
            // — the action's other home — is hidden.  A live session needs
            // its own entry point.
            //
            // The control used to be a bare `macwindow` glyph, which told a
            // sighted person nothing about what it did; it now carries the
            // words "Open on Mac", and the words stand in for the confirmation
            // a tap no longer implies by itself.
            if sessionIsLive, session.supportsMacHostControls {
                Button {
                    confirmingOpenMacApp = true
                } label: {
                    Group {
                        if isOpeningMacApp {
                            ProgressView("Opening on Mac…")
                                .font(.scaled(13, weight: .medium, relativeTo: .footnote))
                        } else {
                            Label("Open on Mac", systemImage: "macwindow")
                                .font(.scaled(13, weight: .medium, relativeTo: .footnote))
                        }
                    }
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .glassCapsule()
                .accessibilityLabel(isOpeningMacApp ? "Opening BotFleet on Mac" : "Open BotFleet on Mac")
                .disabled(isOpeningMacApp)
            }

            NavigationLink { SettingsView() } label: {
                Image(systemName: "gearshape")
                    .font(.scaled(18, weight: .medium, relativeTo: .headline))
                    .foregroundStyle(Color.primary)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .glassCapsule()
            .accessibilityLabel("Settings")
        }
        .padding(.horizontal, 16)
        .padding(.top, 4)
        .padding(.bottom, 12)
    }

    private var headerSubtitle: String {
        let name = session.selectedHostName ?? "Not paired"
        switch session.status {
        case .live: return "\(name) · connected"
        case .connecting: return "\(name) · connecting…"
        case .offline: return "\(name) · offline"
        case .macOffline: return session.isUsingDirectServerRoute ? "Server offline" : "Mac offline"
        case .unauthorized: return "\(name) · unpaired"
        case .unpaired: return "Not paired"
        }
    }

    /// Ask the paired Mac to open or unhide BotFleet.  Failures become human
    /// copy on the global action-error alert — never raw transport errors.
    @MainActor
    private func openMacApp() async {
        isOpeningMacApp = true
        defer { isOpeningMacApp = false }
        do {
            try await session.openDesktopApp()
        } catch {
            // An unauthorized failure already flips the session to
            // .unauthorized, whose banner explains itself — don't also alert.
            if case .live = session.status {
                session.actionError = openMacFailureCopy(error)
            }
        }
    }

    // MARK: - Sections

    private var roomTerms: (singular: String, plural: String, newLabel: String) {
        let singular = session.config?.roomTerminologyLabel ?? "Channel"
        let plural = session.config?.roomTerminologyPlural ?? "Channels"
        return (singular, plural, "New \(singular.lowercased())")
    }

    private func sectionToggle(title: String, count: Int, expanded: Binding<Bool>) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.22)) { expanded.wrappedValue.toggle() }
        } label: {
            HStack(spacing: 8) {
                Text(title.uppercased())
                    .font(.scaled(13, weight: .semibold, relativeTo: .footnote))
                    .tracking(0.4)
                    .foregroundStyle(Color.secondary)
                Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.scaled(11, weight: .bold, relativeTo: .caption2))
                    .foregroundStyle(Color.secondary)
                Spacer(minLength: 0)
                Text("\(count)")
                    .font(.scaled(13, weight: .medium, relativeTo: .footnote))
                    .foregroundStyle(Color.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title), \(count)")
        .accessibilityHint(expanded.wrappedValue ? "Collapse" : "Expand")
        .accessibilityAddTraits(.isHeader)
    }

    // MARK: - Bottom bar

    private var bottomBar: some View {
        GlassGroup(spacing: 8) {
            HStack(spacing: 8) {
                if searchOpen {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.scaled(15, weight: .semibold, relativeTo: .subheadline))
                            .foregroundStyle(Color.secondary)
                        TextField("Search chats", text: $query)
                            .font(.body)
                            .submitLabel(.search)
                            .autocorrectionDisabled()
                            .focused($searchFocused)
                        if !query.isEmpty {
                            Button {
                                query = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(Color.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 16)
                    .frame(height: 52)
                    .glassCapsule()

                    Button("Cancel") {
                        query = ""
                        searchOpen = false
                        searchFocused = false
                    }
                    .font(.scaled(17, relativeTo: .body))
                    .foregroundStyle(Color.primary)
                    .padding(.horizontal, 16)
                    .frame(height: 52)
                    .glassCapsule()
                } else {
                    UpdatesPill(updates: session.state.updates) { showingUpdates = true }
                        .frame(height: 52)

                    GlassButton(systemImage: "magnifyingglass", size: 48, weight: .semibold) {
                        searchOpen = true
                        searchFocused = true
                    }
                    .accessibilityLabel("Search")

                    GlassButton(systemImage: "square.and.pencil", size: 48, weight: .medium) {
                        showingCompose = true
                    }
                    .accessibilityLabel("New")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .animation(.snappy(duration: 0.25), value: searchOpen)
    }

    // MARK: - Data

    // `chatSummaries` walks every chat's transcripts.  Read it once per render
    // (see `roster`) and filter that copy — reading it per row, as these
    // helpers once did, hung the main thread for ~35s (BOTFLEET-3R).

    private var chats: [ChatSummary] {
        chats(in: session.state.chatSummaries)
    }

    private func chats(in all: [ChatSummary]) -> [ChatSummary] {
        guard !query.isEmpty else { return botSummaries(in: all) }
        return all.filter {
            $0.chat.name.localizedCaseInsensitiveContains(query)
                || $0.chat.subtitle.localizedCaseInsensitiveContains(query)
                || $0.preview.localizedCaseInsensitiveContains(query)
        }
    }

    private func isUnsectioned(_ chat: Chat) -> Bool {
        let section = chat.section?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return section.isEmpty
    }

    /// The summaries in the order the Bot List Order choice asks for:
    /// recency as the state built them, or, in manual mode, the owner's
    /// order applied to the bots.  Rooms are not bots, so they keep the
    /// places recency gave them and the bot slots refill around them.
    private func orderedSummaries(_ all: [ChatSummary]) -> [ChatSummary] {
        guard BotListSortMode(configValue: session.config?.botListSortMode) == .manual else { return all }
        let manualBots = BotListOrdering.manuallyOrdered(
            all.filter { if case .bot = $0.chat { return true } else { return false } },
            order: session.config?.botListOrder ?? []
        ) { $0.chat.id }
        var refill = manualBots.makeIterator()
        return all.map { summary in
            if case .bot = summary.chat { return refill.next() ?? summary }
            return summary
        }
    }

    private func botIds(in summaries: [ChatSummary]) -> [String] {
        summaries.compactMap { summary in
            if case .bot = summary.chat { return summary.chat.id }
            return nil
        }
    }

    private var botDragEnabled: Bool {
        query.isEmpty && BotListSortMode(configValue: session.config?.botListSortMode) == .manual
    }

    private func botSummaries(in all: [ChatSummary]) -> [ChatSummary] {
        all.filter { 
            if case .bot = $0.chat { return isUnsectioned($0.chat) }
            return false 
        }
    }

    /// User rooms only.  Bot-to-bot DMs sit in Bot Chats, like the Mac sidebar.
    private func roomSummaries(in all: [ChatSummary]) -> [ChatSummary] {
        all.filter {
            if case .room = $0.chat { return !$0.chat.isBotToBot && isUnsectioned($0.chat) }
            return false
        }
    }

    /// Sections in use, in the Mac's saved order and then by name.  Move To
    /// Section offers the same list, so it is built in one place.
    private var customSectionNames: [String] {
        BotOrganize.sectionNames(
            bots: session.state.bots,
            rooms: session.state.rooms,
            order: session.config?.sidebarSectionOrder ?? []
        )
    }

    private func summaries(forSection section: String, in all: [ChatSummary]) -> [ChatSummary] {
        all.filter {
            !$0.chat.isBotToBot && $0.chat.section?.trimmingCharacters(in: .whitespacesAndNewlines) == section
        }
    }

    /// Stored as a JSON array rather than a comma-joined string, because a section
    /// name may itself contain a comma.  See `CollapsedSections`.
    private var collapsedSections: Set<String> {
        get { CollapsedSections.decode(collapsedSectionsStr) }
        set { collapsedSectionsStr = CollapsedSections.encode(newValue) }
    }

    /// Pre-rename stored key.  Move it onto "Bot Chats" so a collapsed preference survives.
    private func migrateLegacyCollapsedSections() {
        let legacy = "Bot ↔ Bot"
        let current = "Bot Chats"
        var set = collapsedSections
        guard set.contains(legacy) else { return }
        set.remove(legacy)
        set.insert(current)
        collapsedSectionsStr = CollapsedSections.encode(set)
    }

    private func sectionBinding(for section: String) -> Binding<Bool> {
        Binding(
            get: { !collapsedSections.contains(section) },
            set: { expanded in
                var set = collapsedSections
                if expanded {
                    set.remove(section)
                } else {
                    set.insert(section)
                }
                collapsedSectionsStr = CollapsedSections.encode(set)
            }
        )
    }

    private func botChatSummaries(in all: [ChatSummary]) -> [ChatSummary] {
        all.filter(\.chat.isBotToBot)
    }

    private func catalogWindow(for selection: ModelSelection) -> Int? {
        session.cachedInstances
            .first { $0.instanceId == selection.instanceId }?
            .models.options.first { $0.id == selection.model }?
            .contextWindow
    }

    private func fillLabel(for chat: Chat) -> String? {
        guard case let .bot(bot) = chat else { return nil }
        let task = bot.tasks?.first { $0.threadId == bot.threadId }
        return ContextMeterMath.badge(
            used: task?.usage?.lastInput,
            reportedWindow: task?.usage?.contextWindow,
            catalogWindow: catalogWindow(for: task?.modelSelection ?? bot.modelSelection)
        )
    }

    private func fillLabel(task: BotTask, chat: Chat) -> String? {
        guard case let .bot(bot) = chat else { return nil }
        return ContextMeterMath.badge(
            used: task.usage?.lastInput,
            reportedWindow: task.usage?.contextWindow,
            catalogWindow: catalogWindow(for: task.modelSelection ?? bot.modelSelection)
        )
    }

    private func nestedTasks(for chat: Chat) -> [BotTask] {
        guard session.config?.allowsMultipleBotThreads == true else { return [] }
        guard case let .bot(bot) = chat else { return [] }
        let tasks = bot.tasks ?? []
        guard tasks.count >= 2 else { return [] }
        return tasks.sorted { ($0.lastActivity ?? $0.createdAt) > ($1.lastActivity ?? $1.createdAt) }
    }

    private func openTask(_ task: BotTask, in chat: Chat) async {
        guard case let .bot(bot) = chat else { return }
        let live = session.state.bot(bot.id) ?? bot
        // While the bot works, a non-active thread opens for reading only —
        // becoming the execution target stays gated on the turn finishing,
        // exactly as the tab switch was.
        switch threadPickIntent(
            busy: live.busy == true,
            active: task.threadId == live.threadId,
            viewing: session.state.viewingThreadId(forBotId: live.id) != nil,
            canView: true
        ) {
        case .switchTo:
            await session.switchTask(task, for: live)
            if let next = session.state.bot(live.id) { open(Chat.bot(next)) }
        case .view, .viewActive:
            await session.viewThread(task, for: live)
            if let next = session.state.bot(live.id) { open(Chat.bot(next)) }
        case .none:
            // The active thread with no view pinned: nothing to switch or
            // view, but the row was tapped from the list, so the active
            // chat still has to open.
            open(Chat.bot(live))
        }
    }

    /// Chats with an unanswered approval. Whole-fleet work: read it once per
    /// render (see `roster`), never once per row — per-row reads hung the
    /// main thread past the watchdog on large fleets (BOTFLEET-30).
    private var waitingChats: Set<String> {
        let state = session.state
        let threads = Set(state.pendingApprovals.map(\.threadId))
        guard !threads.isEmpty else { return [] }
        var ids = Set<String>()
        for bot in state.bots where threads.contains(bot.threadId) { ids.insert(bot.id) }
        for room in state.rooms where threads.contains(room.threadId) { ids.insert(room.id) }
        return ids
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.scaled(13, weight: .semibold, relativeTo: .footnote))
            .tracking(0.4)
            .foregroundStyle(Color.secondary)
            .padding(.horizontal, 20)
    }

    // MARK: - Managing a chat
    //
    // The long-press menu mirrors the desktop sidebar's (`BotContextMenu` and
    // `RoomContextMenu` in src/components/Sidebar.tsx), in the same order.
    // The rules for what is allowed live in `BotOrganize`.

    @ViewBuilder
    private func rowMenu(for chat: Chat) -> some View {
        switch chat {
        case let .bot(bot):
            botMenu(for: bot, chat: chat)
        case let .room(room):
            roomMenu(for: room, chat: chat)
        }
    }

    @ViewBuilder
    private func botMenu(for bot: Bot, chat: Chat) -> some View {
        Button(bot.pinned == true ? "Unpin" : "Pin", systemImage: bot.pinned == true ? "pin.slash" : "pin") {
            Task { await session.organizeBot(bot, .pin(bot.pinned != true)) }
        }
        chiefMenuItem(for: bot)
        Button("Move To Section", systemImage: "folder") {
            sectionTarget = chat
        }
        Button("Mark As Unread", systemImage: "circlebadge") {
            markUnread(bot, chat: chat)
        }
        Divider()
        archiveMenuItem(for: bot)
        Button("Delete Bot", systemImage: "trash", role: .destructive) {
            pendingDelete = chat
        }
    }

    /// Removing the role is always allowed.  Making a bot Chief of Staff
    /// needs an engine that can coordinate the others; when it cannot, the
    /// item stays, off, with the reason under it.
    @ViewBuilder
    private func chiefMenuItem(for bot: Bot) -> some View {
        if bot.chiefOfStaff == true {
            Button("Remove Chief Of Staff", systemImage: "crown") {
                Task { await session.organizeBot(bot, .chiefOfStaff(false)) }
            }
        } else if let reason = BotOrganize.makeChiefBlockReason(for: bot, instances: session.cachedInstances) {
            Button("Make Chief Of Staff", systemImage: "crown") {}
                .disabled(true)
                .accessibilityHint(reason)
            Text(reason)
        } else {
            Button("Make Chief Of Staff", systemImage: "crown") {
                Task { await session.organizeBot(bot, .chiefOfStaff(true)) }
            }
        }
    }

    @ViewBuilder
    private func archiveMenuItem(for bot: Bot) -> some View {
        if let reason = BotOrganize.archiveBlockReason(for: bot, among: session.state.bots) {
            Button("Archive", systemImage: "archivebox") {}
                .disabled(true)
                .accessibilityHint(reason)
            Text(reason)
        } else {
            // The open chat closes itself once its bot is archived (iPad:
            // `selectedChatIsGone`; phone: no chat is open under the list).
            Button("Archive", systemImage: "archivebox") {
                Task { await session.organizeBot(bot, .archive) }
            }
        }
    }

    @ViewBuilder
    private func roomMenu(for room: Room, chat: Chat) -> some View {
        Button("Move To Section", systemImage: "folder") {
            sectionTarget = chat
        }
        Divider()
        Button(
            BotOrganize.deleteRoomConfirmation(name: room.name, roomTerm: roomTerms.singular).confirmLabel,
            systemImage: "trash",
            role: .destructive
        ) {
            pendingDelete = chat
        }
    }

    /// The open chat marks itself read the moment it sees unread, so on iPad
    /// it closes first, or the mark would be undone straight away.
    private func markUnread(_ bot: Bot, chat: Chat) {
        if usesSplitView, selectedChat == chat { selectedChat = nil }
        Task { await session.organizeBot(bot, .markUnread) }
    }

    private func delete(_ chat: Chat) async {
        do {
            switch chat {
            case let .bot(bot): try await session.deleteBot(bot)
            case let .room(room): try await session.deleteRoom(room)
            }
        } catch {
            session.recordActionError(error)
        }
    }

    private func move(_ chat: Chat, to section: String?) async {
        switch chat {
        case let .bot(bot): await session.organizeBot(bot, .moveToSection(section))
        case let .room(room): await session.moveRoom(room, toSection: section)
        }
    }

    private var archivedCount: Int {
        session.state.bots.filter { $0.hidden == true }.count
    }

    /// Collapsed at the foot of the roster, like the desktop's Archived Bots
    /// control.  Opens the list with Restore.
    private var archivedFooter: some View {
        Button {
            showingArchived = true
        } label: {
            HStack(spacing: 8) {
                Text("Archived Bots".uppercased())
                    .font(.scaled(13, weight: .semibold, relativeTo: .footnote))
                    .tracking(0.4)
                    .foregroundStyle(Color.secondary)
                Image(systemName: "chevron.right")
                    .font(.scaled(11, weight: .bold, relativeTo: .caption2))
                    .foregroundStyle(Color.secondary)
                Spacer(minLength: 0)
                Text("\(archivedCount)")
                    .font(.scaled(13, weight: .medium, relativeTo: .footnote))
                    .foregroundStyle(Color.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Archived Bots, \(archivedCount)")
        .accessibilityHint("Opens the list of archived bots")
    }

    /// The sheets and the delete confirmation that the long-press menu
    /// opens, hosted once for the whole screen rather than on every row.
    private var rosterManagement: RosterManagementModifier {
        RosterManagementModifier(
            pendingDelete: $pendingDelete,
            sectionTarget: $sectionTarget,
            showingArchived: $showingArchived,
            selectedChatIsGone: selectedChat?.isGone(in: session.state) ?? false,
            roomTerm: roomTerms.singular,
            sections: customSectionNames,
            onDelete: { chat in
                Task { await delete(chat) }
            },
            onMove: { chat, section in
                Task { await move(chat, to: section) }
            },
            onSelectedChatGone: {
                selectedChat = nil
            }
        )
    }
}

/// Hosts what the roster's long-press menu opens: Move To Section, Archived
/// Bots, and the delete confirmation.  On iPad it also lets go of a selected
/// chat once that chat is deleted or archived, because the detail column has
/// no back step that would close it.
private struct RosterManagementModifier: ViewModifier {
    @Binding var pendingDelete: Chat?
    @Binding var sectionTarget: Chat?
    @Binding var showingArchived: Bool
    let selectedChatIsGone: Bool
    let roomTerm: String
    let sections: [String]
    let onDelete: (Chat) -> Void
    let onMove: (Chat, String?) -> Void
    let onSelectedChatGone: () -> Void

    func body(content: Content) -> some View {
        content
            .sheet(item: $sectionTarget) { chat in
                SectionPickerSheet(
                    current: BotOrganize.normalizedSection(chat.section),
                    sections: sections,
                    onAssign: { section in onMove(chat, section) }
                )
            }
            .sheet(isPresented: $showingArchived) {
                ArchivedBotsView()
            }
            .modifier(DeleteChatAlert(target: $pendingDelete, roomTerm: roomTerm, onConfirm: onDelete))
            .onChange(of: selectedChatIsGone) { _, gone in
                if gone { onSelectedChatGone() }
            }
    }
}

// MARK: - Rows and tiles

/// List-row control that creates a room using the configured terminology.
struct NewRoomRow: View {
    let label: String

    var body: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
                    .foregroundStyle(Color.secondary.opacity(0.6))
                Image(systemName: "plus")
                    .font(.scaled(18, weight: .medium, relativeTo: .headline))
                    .foregroundStyle(Color.secondary)
            }
            .frame(width: 52, height: 52)
            Text(label)
                .font(.scaled(17, weight: .semibold, relativeTo: .body))
                .foregroundStyle(Color.secondary)
            Spacer(minLength: 0)
        }
        .padding(.leading, 28)
        .padding(.trailing, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

/// A room as a round tile: the first two members' mascots stacked, its name
/// beneath. `nil` is the "make one" tile.
struct GroupTile: View {
    let room: Room?
    @EnvironmentObject private var session: Session

    var body: some View {
        VStack(spacing: 7) {
            ZStack {
                if let room {
                    Circle().fill(Color.secondary.opacity(0.14))
                    let bots = memberBots(room)
                    if let first = bots.first {
                        BotAvatarView(bot: first, size: 34, state: .happy, animated: false)
                            .offset(x: -9, y: -6)
                    }
                    if bots.count > 1 {
                        BotAvatarView(bot: bots[1], size: 30, state: .happy, animated: false)
                            .padding(2)
                            .background(Circle().fill(Color(uiColor: .systemBackground)))
                            .offset(x: 11, y: 9)
                    }
                    if room.unread {
                        Circle()
                            .fill(BotPalette.color("blue"))
                            .frame(width: 10, height: 10)
                            .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                            .padding(3)
                    }
                } else {
                    Circle()
                        .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [4, 4]))
                        .foregroundStyle(Color.secondary.opacity(0.6))
                    Image(systemName: "plus")
                        .font(.scaled(22, weight: .medium, relativeTo: .title2))
                        .foregroundStyle(Color.secondary)
                }
            }
            .frame(width: 64, height: 64)

            Text(room?.name ?? "New")
                .font(.scaled(12, weight: .medium, relativeTo: .caption))
                .foregroundStyle(room == nil ? Color.secondary : Color.primary)
                .lineLimit(1)
        }
        // A floor, not a lid: a fixed width truncated the name at the
        // accessibility text sizes.
        .frame(minWidth: 76)
        .contentShape(Rectangle())
    }

    private func memberBots(_ room: Room) -> [Bot] {
        room.memberIds.compactMap { session.state.bot($0) }
    }
}

struct ThreadRow: View {
    let task: BotTask
    var active = false
    /// Open for reading while another thread runs. The eye says which of
    /// the non-active rows is on screen; the active row keeps no mark.
    var viewed = false
    var fill: String? = nil

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: viewed ? "eye" : "text.bubble")
                .font(.scaled(14, weight: .medium, relativeTo: .footnote))
                .foregroundStyle(Color.secondary)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(task.title.isEmpty ? "Untitled Thread" : task.title)
                        .font(.scaled(15, weight: active ? .semibold : .regular, relativeTo: .subheadline))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                    if let fill {
                        Text(fill)
                            .font(.scaled(11, weight: .medium, relativeTo: .caption2))
                            .monospacedDigit()
                            .foregroundStyle(Color.secondary)
                    }
                }
                HStack(spacing: 4) {
                    Text(RelativeStamp.list(task.lastActivity ?? task.createdAt))
                    if viewed {
                        Text("· Viewing")
                    }
                }
                .font(.scaled(12, relativeTo: .caption))
                .foregroundStyle(Color.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, 44)
        .padding(.trailing, 16)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .accessibilityLabel(
            (task.title.isEmpty ? "Untitled Thread" : task.title) + (viewed ? ", viewing" : "")
        )
    }
}

struct ChatRow: View {
    let chat: Chat
    let preview: String
    let at: Double
    var state: BotState = .idle
    var waiting = false
    var last = false
    var fill: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            // the unread dot, in the bot's own colour, at the very edge
            ZStack {
                if chat.unread && !chat.busy {
                    Circle()
                        .fill(BotPalette.color(chat.color))
                        .frame(width: 10, height: 10)
                }
            }
            .frame(width: 22)
            .frame(maxHeight: .infinity)

            HStack(alignment: .top, spacing: 14) {
                // An Off bot keeps its place in the list, dimmed and grey, so
                // it reads as switched off rather than merely quiet.
                ChatAvatarView(chat: chat, size: 52, state: state, animated: state.showsActivity)
                    .opacity(chat.isOff ? 0.5 : 1)
                    .saturation(chat.isOff ? 0 : 1)
                    // After the dimming, so the provider badge stays legible on an Off bot.
                    .providerBadge(for: chat, avatarSize: 52)
                    .padding(.top, 12)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(chat.name)
                            .font(.scaled(17, weight: .semibold, relativeTo: .body))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                            .layoutPriority(1)

                        if let fill {
                            Text(fill)
                                .font(.scaled(12, weight: .medium, relativeTo: .caption))
                                .monospacedDigit()
                                .foregroundStyle(Color.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.secondary.opacity(0.15)))
                                .accessibilityLabel("Context \(fill) used")
                        }

                        if chat.isOff {
                            Text("Off")
                                .font(.scaled(12, weight: .semibold, relativeTo: .caption))
                                .foregroundStyle(Color.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.secondary.opacity(0.18)))
                                .accessibilityLabel("Off")
                        }

                        // the bot's job, the way the desktop shows it
                        if !chat.subtitle.isEmpty {
                            Text(chat.subtitle)
                                .font(.scaled(13, relativeTo: .footnote))
                                .foregroundStyle(Color.secondary)
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(Color.secondary.opacity(0.15)))
                        }

                        Spacer(minLength: 4)

                        Text(RelativeStamp.list(at))
                            .font(.scaled(15, relativeTo: .subheadline))
                            .foregroundStyle(Color.secondary)
                            .fixedSize()
                        Image(systemName: "chevron.right")
                            .font(.scaled(13, weight: .semibold, relativeTo: .footnote))
                            .foregroundStyle(Color.secondary.opacity(0.5))
                    }

                    HStack(alignment: .top, spacing: 8) {
                        // one line for every bot, so the rows keep one rhythm
                        Text(preview.isEmpty ? " " : preview)
                            .font(.scaled(15, relativeTo: .subheadline))
                            .foregroundStyle(Color.secondary)
                            .lineLimit(1)

                        Spacer(minLength: 0)

                        if chat.busy {
                            ProgressView().controlSize(.mini).padding(.top, 3)
                        }
                    }

                    if waiting {
                        Label("Waiting on you", systemImage: "hand.raised.fill")
                            .font(.scaled(12, weight: .semibold, relativeTo: .caption))
                            // The palette runs light, so white here vanishes on the
                            // near-white bot colours; the helper picks the legibility.
                            .foregroundStyle(BotPalette.contrastingForeground(for: chat.color))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(BotPalette.color(chat.color)))
                            .padding(.top, 4)
                    }
                }
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .bottom) {
                    if !last { Divider() }
                }
            }
            .padding(.trailing, 16)
        }
        .padding(.leading, 6)
        .contentShape(Rectangle())
    }
}

/// The floating pill: who is doing what right now, at a glance.
struct UpdatesPill: View {
    let updates: [ChatUpdate]
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if !updates.isEmpty {
                    MascotStack(
                        colors: Array(updates.prefix(3).map(\.chat.color)),
                        chats: Array(updates.prefix(3).map(\.chat))
                    )
                }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if let first = updates.first, first.kind == .needsYou {
                            Image(systemName: "hand.raised.fill")
                                .font(.scaled(11, weight: .bold, relativeTo: .caption2))
                                .foregroundStyle(BotPalette.color(first.chat.color))
                        }
                        Text(headline)
                    }
                    .font(.scaled(14, weight: .semibold, relativeTo: .footnote))
                    .foregroundStyle(updates.isEmpty ? Color.secondary : Color.primary)
                    .lineLimit(1)

                    Text(subline)
                        .font(.scaled(12, relativeTo: .caption))
                        .foregroundStyle(Color.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.up")
                    .font(.scaled(12, weight: .bold, relativeTo: .caption))
                    .foregroundStyle(Color.secondary)
            }
            .padding(.leading, updates.isEmpty ? 16 : 7)
            .padding(.trailing, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassCapsule()
        // Both lines, in one label: naming only the group left out the
        // state and the line under it, and naming only those left out the
        // group.
        .accessibilityLabel("Updates: \(headline).\u{00A0} \(subline)")
    }

    /// The line the pill leads with, kept beside the body so the
    /// accessibility label can carry it too.
    private var headline: String {
        guard let first = updates.first else { return "All quiet" }
        switch first.kind {
        case .needsYou: return "\(first.chat.name) needs you"
        case .working: return "\(first.chat.name) is working"
        case .toReview: return "\(first.chat.name) has an update"
        }
    }

    private var subline: String {
        guard let first = updates.first else { return "Nothing needs you" }
        let rest = updates.count - 1
        if rest == 0 { return first.line.isEmpty ? " " : first.line }
        return rest == 1 ? "1 more update" : "\(rest) more updates"
    }
}

/// Up to three mascots overlapping, the way a group of faces reads at a glance.
struct MascotStack: View {
    let colors: [String]
    /// The chats behind `colors`, when they are known: each bot's face then
    /// wears its model badge like every other avatar.
    var chats: [Chat] = []
    var size: CGFloat = 28
    var overlap: CGFloat = 12

    var body: some View {
        HStack(spacing: -overlap) {
            ForEach(Array(colors.enumerated()), id: \.offset) { index, color in
                BotMascot(color: color, size: size, state: .idle, animated: false)
                    .providerBadge(for: chats.indices.contains(index) ? chats[index] : nil, avatarSize: size)
                    .padding(2)
                    .background(Circle().fill(Color(uiColor: .systemBackground)))
                    // Each face sits above the next, so its badge is not
                    // covered by the face that overlaps it.
                    .zIndex(Double(colors.count - index))
            }
        }
    }
}

/// Connection state, shown only when it is not "fine".
struct StatusBanner: View {
    @EnvironmentObject private var session: Session
    @State private var isOpening = false
    @State private var openError: String?
    /// Raising the desktop is a physical action on a computer the person is
    /// not holding, so it is confirmed before it is sent.
    @State private var confirmingOpenMac = false

    var body: some View {
        Group {
            switch session.status {
            case .live, .unpaired:
                EmptyView()
            case .connecting:
                if isOpening {
                    banner("Opening BotFleet on Mac…", systemImage: "arrow.triangle.2.circlepath", tint: .secondary)
                } else {
                    banner("Connecting…", systemImage: "arrow.triangle.2.circlepath", tint: .secondary)
                }
            case let .offline(reason):
                VStack(spacing: 6) {
                    banner(reason, systemImage: "wifi.slash", tint: .orange)
                    openMacBanner
                }
            case .macOffline:
                // This used to be deliberately left without an "open on Mac"
                // follow-up: the call went out over the same route that was
                // failing with gateway errors, so offering it only produced a
                // second failure.  That objection no longer holds — the
                // harness now answers a refused launch with the wording that
                // names the setting to change, so the button is the way a
                // person finds out why.  The banner above still refreshes the
                // connection on a default tap; this second one asks the Mac to
                // come up.
                VStack(spacing: 6) {
                    banner(
                        session.isUsingDirectServerRoute ? "BotFleet server is not reachable" : "Your Mac is not running BotFleet",
                        systemImage: "wifi.slash",
                        tint: .orange
                    )
                    openMacBanner
                }
            case .unauthorized:
                banner(
                    session.isUsingDirectServerRoute ? "This phone was unpaired on the server." : "This phone was unpaired on the computer.",
                    systemImage: "lock.slash", tint: .red
                )
            }
        }
        .animation(.default, value: session.status)
        .animation(.default, value: isOpening)
        .animation(.default, value: openError)
        .onChange(of: session.status) { _ in
            openError = nil
        }
        .confirmationDialog(
            "Open BotFleet on Mac?",
            isPresented: $confirmingOpenMac,
            titleVisibility: .visible
        ) {
            Button("Open BotFleet") {
                Task { await openMacApp() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(openMacConfirmationMessage(session.connection?.name))
        }
    }

    /// The launch control's second home, shared by the offline and
    /// Mac-offline banners.  It confirms rather than sends, and says why a
    /// launch was refused when the harness says so.
    @ViewBuilder
    private var openMacBanner: some View {
        if session.supportsMacHostControls {
            if isOpening {
                banner("Opening BotFleet on Mac…", systemImage: "arrow.triangle.2.circlepath", tint: .secondary)
            } else if let openError {
                banner(openError, systemImage: "exclamationmark.triangle", tint: .red) {
                    confirmingOpenMac = true
                }
            } else {
                banner("Open BotFleet on Mac", systemImage: "macwindow", tint: .secondary) {
                    confirmingOpenMac = true
                }
            }
        }
    }

    private func banner(_ text: String, systemImage: String, tint: Color, action: (() -> Void)? = nil) -> some View {
        Button {
            if let action {
                action()
            } else {
                Task { await session.refresh() }
            }
        } label: {
            Label(text, systemImage: systemImage)
                .font(.footnote)
                .foregroundStyle(tint)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .glassCapsule(interactive: true)
                .padding(.bottom, 4)
        }
        .buttonStyle(.plain)
        .disabled(isOpening)
    }

    @MainActor
    private func openMacApp() async {
        isOpening = true
        openError = nil
        do {
            try await session.openDesktopApp()
            await session.refresh()
        } catch {
            openError = openMacFailureCopy(error)
        }
        isOpening = false
    }
}

/// What the confirmation says, wherever it is shown: what will happen, on
/// which computer, and where the toggle that governs it lives.
fileprivate func openMacConfirmationMessage(_ computerName: String?) -> String {
    let computer = computerName ?? "your Mac"
    return "This will launch the BotFleet desktop window on your Mac (\(computer)).\u{00A0} iOS Mac App Launch can be managed in Mac settings."
}

/// One failure string for both call sites, so the header and the offline
/// banner never disagree.  The harness's own refusal — "Opening the desktop
/// app from iOS is disabled in Mac settings", or the not-from-this-computer
/// refusal — is the only copy that names what to change, so it passes
/// through under a lead-in, the way `Session.swift` already frames a server
/// message.  Only a failure with no server wording falls back to the generic
/// transport advice.
fileprivate func openMacFailureCopy(_ error: Error) -> String {
    let lead = "Could not open BotFleet on Mac."
    if let api = error as? APIError, let message = api.errorDescription, !message.isEmpty {
        return "\(lead)\u{00A0} \(message)"
    }
    return "\(lead)\u{00A0} Check that your Mac is awake and reachable."
}

private struct SearchTranscriptContext: View {
    let landing: Session.SearchLanding
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(landing.messages, id: \.searchContextIdentity) { message in
                            let isMatch = message.id.utf8.elementsEqual(landing.hit.messageId.utf8)
                            if let text = displayText(message, isMatch: isMatch) {
                                row(message, text: text, isMatch: isMatch)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                }
                .task(id: landing.id) {
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    proxy.scrollTo(Data(landing.hit.messageId.utf8), anchor: .center)
                }
            }
            .navigationTitle(landing.hit.task ?? (landing.hit.name.isEmpty ? "Message Context" : landing.hit.name))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
    }

    private func displayText(_ message: Message, isMatch: Bool) -> String? {
        let text = message.text ?? message.card?.title ?? message.tool?.name
        if let text, !text.isEmpty { return text }
        return isMatch ? landing.hit.snippet : nil
    }

    private func row(_ message: Message, text: String, isMatch: Bool) -> some View {
        let speaker: String
        switch message.role {
        case .user: speaker = "You"
        case .bot: speaker = message.from?.name ?? landing.hit.name
        case .system: speaker = "System"
        }
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(speaker).font(.subheadline.weight(.semibold))
                if isMatch { Text("Search Match").font(.caption).foregroundStyle(.secondary) }
            }
            Text(verbatim: text).textSelection(.enabled)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isMatch ? Color.accentColor.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
        .id(message.searchContextIdentity)
    }
}

private extension Message {
    var searchContextIdentity: Data { Data(id.utf8) }
}

private extension SearchHit {
    var searchResultIdentity: Data { Data(id.utf8) }
}

struct SearchHitRow: View {
    let hit: SearchHit

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: hit.role == .user ? "person.fill" : "bubble.left.fill")
                .foregroundStyle(Color.secondary)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.secondary.opacity(0.13)))

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(hit.from ?? hit.name).font(.scaled(15, weight: .semibold, relativeTo: .subheadline))
                    if let task = hit.task, !task.isEmpty {
                        Text(task).font(.scaled(12, relativeTo: .caption)).foregroundStyle(Color.secondary)
                    }
                    Spacer()
                    Text(RelativeStamp.list(hit.at))
                        .font(.scaled(12, relativeTo: .caption))
                        .foregroundStyle(Color.secondary)
                }
                Text(hit.snippet)
                    .font(.scaled(14, relativeTo: .footnote))
                    .foregroundStyle(Color.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }
}

/// Timestamps the way a messaging app writes them.
enum RelativeStamp {
    /// Roster: time today, weekday this week, date beyond that.
    static func list(_ at: Double) -> String {
        guard at > 0 else { return "" }
        let date = Date(timeIntervalSince1970: at / 1000)
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return date.formatted(date: .omitted, time: .shortened)
        }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if let week = calendar.date(byAdding: .day, value: -6, to: Date()), date > week {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }

    /// In a transcript: enough to place a gap in the conversation.
    static func separator(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        if calendar.isDateInToday(date) { return "Today \(time)" }
        if calendar.isDateInYesterday(date) { return "Yesterday \(time)" }
        return "\(date.formatted(.dateTime.day().month(.abbreviated))) \(time)"
    }
}

/// Dragging a bot row onto another bot row, in manual order mode.  The
/// list is a scroll stack rather than a `List`, so the drag is the
/// platform's drag-and-drop: long-press a row, drop it on the row whose
/// place it should take.  Rooms never drag and are never drop targets.
private struct BotDragModifier: ViewModifier {
    let chat: Chat
    let enabled: Bool
    let onDrop: (String) -> Void

    func body(content: Content) -> some View {
        if enabled, case .bot = chat {
            content
                .draggable(chat.id)
                .dropDestination(for: String.self) { items, _ in
                    guard let dragged = items.first, dragged != chat.id else { return false }
                    onDrop(dragged)
                    return true
                }
        } else {
            content
        }
    }
}

/// Dragging a section header onto another section header reorders the
/// sections; the order is the harness's, shared with the Mac.
private struct SectionDragModifier: ViewModifier {
    let name: String
    let enabled: Bool
    let onDrop: (String) -> Void

    func body(content: Content) -> some View {
        if enabled {
            content
                .draggable(name)
                .dropDestination(for: String.self) { items, _ in
                    guard let dragged = items.first, dragged != name else { return false }
                    onDrop(dragged)
                    return true
                }
        } else {
            content
        }
    }
}
