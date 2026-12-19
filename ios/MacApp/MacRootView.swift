import SwiftUI
import CompanionCore
#if os(macOS)
import AppKit
#endif

public struct MacRootView: View {
    @EnvironmentObject private var session: MacSession
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var history = MacConversationHistory()
    @State private var canStepBack = false
    @State private var canStepForward = false
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif

    public init() {}

    private func navigation(groups: [MacSidebarGroup]) -> some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            MacSidebarView(groups: groups)
                .navigationSplitViewColumnWidth(min: 220, ideal: 260, max: 320)
        } content: {
            MacThreadListView()
                .navigationSplitViewColumnWidth(min: 240, ideal: 280, max: 360)
        } detail: {
            VStack(spacing: 0) {
                MacFaultBannerStrip(session: session)
                HSplitView {
                    MacDetailChatView()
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
        }
        .navigationTitle(session.activeTitle)
    }

    private func searchFleetAction(asQuickSwitcher: Bool = false) -> (() -> Void)? {
        guard session.canPresentFleetSearch else { return nil }
        return {
            if asQuickSwitcher, !session.canUseMainWindowKeyboardShortcuts { return }
            session.presentFleetSearch(asQuickSwitcher: asQuickSwitcher)
        }
    }

    private func rememberedNavigation(groups: [MacSidebarGroup]) -> some View {
        navigation(groups: groups)
            .onChange(of: session.historySelection, initial: true) { _, selection in
                history.update(selection)
                refreshHistoryActions()
            }
            .onChange(of: session.state.bots) { _, _ in refreshHistoryActions() }
            .onChange(of: session.state.rooms) { _, _ in refreshHistoryActions() }
    }

    private func sidebarBotNavigation(groups: [MacSidebarGroup]) -> MacSidebarBotNavigation? {
        guard let connection = session.fleetSearchTarget, session.fleetSearchPresentation == nil else { return nil }
        let order = MacSidebarBotOrder(groups: groups)
        return MacSidebarBotNavigation(order: order, currentBotID: session.selectedBotId) { shortcut in
            // Read the selection at invocation so repeated key presses keep moving
            // even before the menu has been rebuilt.
            guard let bot = order.destination(for: shortcut, from: session.selectedBotId) else { return }
            session.selectSidebarBotFromKeyboard(bot.id, on: connection)
        }
    }

    // Avoid scanning roster ownership for every streamed token and composer keystroke.
    private func refreshHistoryActions() {
        guard let current = session.historyTarget else {
            canStepBack = false
            canStepForward = false
            return
        }
        let eligible = session.historyDestinations(in: history, from: current)
        canStepBack = history.destination(.back, from: current, allowing: eligible.contains) != nil
        canStepForward = history.destination(.forward, from: current, allowing: eligible.contains) != nil
    }

    private func historyAction(_ direction: MacConversationHistory.Direction) -> (() -> Void)? {
        guard (direction == .back ? canStepBack : canStepForward),
              let connection = session.fleetSearchTarget, session.historyTarget != nil else { return nil }
        return {
            // A second key press may arrive before SwiftUI renders the first move.
            guard session.fleetSearchTarget == connection, let current = session.historyTarget else { return }
            let eligible = session.historyDestinations(in: history, from: current)
            var updated = history
            guard let next = updated.move(direction, from: current, allowing: eligible.contains),
                  session.revisitConversation(next) else { return }
            history = updated
            refreshHistoryActions()
        }
    }

    public var body: some View {
        let groups = session.sidebarGroups
        let back = historyAction(.back)
        let forward = historyAction(.forward)
        rememberedNavigation(groups: groups)
        .focusedSceneValue(\.showChatsAndThreads, {
            guard session.canUseMainWindowKeyboardShortcuts else { return }
            columnVisibility = .all
        })
        .focusedSceneValue(\.previousConversation, back)
        .focusedSceneValue(\.nextConversation, forward)
        .focusedSceneValue(\.sidebarBotNavigation, sidebarBotNavigation(groups: groups))
        .focusedSceneValue(\.openQuickSwitcher, searchFleetAction(asQuickSwitcher: true))
        .focusedSceneValue(\.searchFleet, searchFleetAction())
        .sheet(item: $session.fleetSearchPresentation) { presentation in
            MacFleetSearchView(presentation: presentation)
        }
        .sheet(isPresented: $session.isPresentingChatFiles) {
            if let connection = session.chatFileConnection {
                MacChatFileLibraryView(connection: connection)
                    .id(connection)
            }
        }
        .onChange(of: session.chatFileConnection) { _, _ in session.isPresentingChatFiles = false }
        .sheet(isPresented: $session.isPresentingNewRoom) {
            MacNewRoomSheet()
        }
        .sheet(item: $session.newBotSection) { target in
            MacBotSectionSheet(target: target)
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
        .sheet(item: Binding(
            get: { session.skillReview },
            set: { if $0 == nil { session.dismissSkillReview() } }
        )) { review in
            MacConversationSkillReviewSheet(review: review)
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
            ToolbarItemGroup(placement: .navigation) {
                Button("Back", systemImage: "chevron.backward") { back?() }
                    .disabled(back == nil)
                    .help("Go back to the previous conversation (⌘[)")
                Button("Forward", systemImage: "chevron.forward") { forward?() }
                    .disabled(forward == nil)
                    .help("Go forward to the next conversation (⌘])")
            }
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
        let hostName = session.shownHost.endpointLabel(thisMacLabel: "This Mac")
        switch session.status {
        case .connected: return "Chats From \(hostName)"
        case .connecting where session.shownHost.isServer: return "Connecting to \(hostName)…"
        case .disconnected where session.shownHost.isServer: return "Disconnected From \(hostName)"
        default: return session.status.displayText
        }
    }
}

struct MacSidebarBotNavigation {
    let order: MacSidebarBotOrder
    let currentBotID: String?
    let select: (MacSidebarBotOrder.Shortcut) -> Void

    func canCycle(_ shortcut: MacSidebarBotOrder.Shortcut) -> Bool {
        guard let bot = order.destination(for: shortcut, from: currentBotID) else { return false }
        return currentBotID?.utf8.elementsEqual(bot.id.utf8) != true
    }
}

struct MacSidebarBotCommands: View {
    @FocusedValue(\.sidebarBotNavigation) private var navigation

    var body: some View {
        Group {
            Button("Previous Bot") { navigation?.select(.previous) }
                .keyboardShortcut("[", modifiers: [.command, .shift])
                .disabled(navigation?.canCycle(.previous) != true)
            Button("Next Bot") { navigation?.select(.next) }
                .keyboardShortcut("]", modifiers: [.command, .shift])
                .disabled(navigation?.canCycle(.next) != true)
            if let navigation {
                Menu("Go To Bot") {
                    ForEach(1...9, id: \.self) { position in
                        let shortcut = MacSidebarBotOrder.Shortcut.numbered(position)
                        if let bot = navigation.order.destination(for: shortcut, from: nil) {
                            Button(bot.name) { navigation.select(shortcut) }
                                .keyboardShortcut(KeyEquivalent(Character(String(position))), modifiers: [.command, .option])
                        }
                    }
                }
            }
        }
    }
}

struct MacChatsAndThreadsCommand: View {
    @FocusedValue(\.showChatsAndThreads) private var showChatsAndThreads

    var body: some View {
        Button("Chat and Threads") { showChatsAndThreads?() }
            .keyboardShortcut("1", modifiers: .command)
            .disabled(showChatsAndThreads == nil)
    }
}

extension FocusedValues {
    @Entry var showChatsAndThreads: (() -> Void)?
    @Entry var sidebarBotNavigation: MacSidebarBotNavigation?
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
        return "\(label).\u{00A0} Open another host’s chats in Settings › Servers."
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
    @State private var roomEdit: MacRoomEdit?
    let groups: [MacSidebarGroup]
    #if os(macOS)
    @Environment(\.openSettings) private var openSettings
    #endif

    var body: some View {
        let queueSummaries = session.nativeQueueSidebarSummaries
        let displayedSections = groups.filter { $0.id.hasPrefix("section:") }.map(\.title)
        VStack(spacing: 0) {
            List(selection: $session.selection) {
                if groups.isEmpty {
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
                ForEach(groups) { group in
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
                                mascotExpression: mascotExpression,
                                queueSummary: queueSummaries[Data(bot.id.utf8)]
                            )
                            .tag(SidebarSelection.bot(bot.id))
                            .contextMenu {
                                if session.canManageBots {
                                    MacBotMenuActions(bot: bot, route: session.archiveRoute)
                                }
                            }
                        }
                        .onMove(perform: session.botListSortMode == .manual ? { source, destination in
                            session.withCurrentSidebar { await $0.moveBotsInSidebar(group: group, from: source, to: destination) }
                        } : nil)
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
                                if session.canOrganizeRoom(room) {
                                    MacRoomMenuActions(room: room, edit: $roomEdit)
                                }
                            }
                        }
                    } header: {
                        MacSectionHeader(group: group)
                    }
                }
                .onMove { source, destination in
                    session.withCurrentSidebar {
                        await $0.moveSidebarSections(from: source, to: destination, displayed: displayedSections)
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
                let archived = BotOrganize.archivedBots(session.state.bots)
                if session.canManageBots, !archived.isEmpty {
                    let route = session.archiveRoute
                    Menu("Archived Bots", systemImage: "archivebox") {
                        ForEach(archived) { bot in
                            Button("Restore \(bot.name)") {
                                Task {
                                    await session.organizeBot(bot, .restore, on: route, notice: "Restored \(bot.name).")
                                }
                            }
                        }
                    }
                    .labelStyle(.iconOnly)
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Restore an archived bot")
                }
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
        .sheet(item: $roomEdit) { edit in
            if edit.field == .members {
                MacRoomMembersSheet(room: edit.room, route: edit.route)
            } else {
                MacRoomEditSheet(edit: edit)
            }
        }
        .task(id: session.status.isConnected) {
            guard session.status.isConnected else { return }
            await session.refreshModelWindows()
        }
    }
}

struct MacBotSectionTarget: Identifiable {
    let id = UUID()
    let bot: Bot
    let route: UUID
}

private struct MacBotSectionSheet: View {
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    let target: MacBotSectionTarget

    var body: some View {
        let section = BotOrganize.sectionName(from: name)
        VStack(alignment: .leading, spacing: 16) {
            Text("Move \(target.bot.name) to a New Section").font(.headline)
            TextField("Section Name", text: $name)
                .onChange(of: name) { _, value in name = BotOrganize.cappedSectionInput(value) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Move") {
                    guard let section else { return }
                    dismiss()
                    Task {
                        await session.organizeBot(
                            target.bot, .moveToSection(section), on: target.route,
                            notice: "Moved \(target.bot.name) to \(section)."
                        )
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(section == nil || session.archiveRoute != target.route)
            }
        }
        .padding(24)
        .frame(width: 380)
        .onChange(of: session.archiveRoute) { _, _ in dismiss() }
    }
}

struct MacBotMenuActions: View {
    @EnvironmentObject private var session: MacSession
    let bot: Bot
    let route: UUID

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
                    on: route,
                    notice: bot.pinned == true ? "Unpinned \(bot.name)." : "Pinned \(bot.name)."
                )
            }
        }
        .help(bot.pinned == true ? "Unpin this bot" : "Keep this bot at the top")
        if session.harnessClient != nil { chiefItem }
        Button(bot.unread ? "Mark As Read" : "Mark As Unread", systemImage: "circlebadge") {
            Task {
                await session.organizeBot(
                    bot, BotOrganizePatch(unread: !bot.unread), on: route,
                    notice: bot.unread ? "Marked \(bot.name) read." : "Marked \(bot.name) unread."
                )
            }
        }
        .help(bot.unread ? "Clear the unread badge" : "Show an unread badge for this bot")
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
                        on: route,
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
                        on: route,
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
                Task { await session.organizeBot(bot, .archive, on: route, notice: "Archived \(bot.name).") }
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
                        on: route,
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
                            on: route,
                            notice: "Moved \(bot.name) to \(name)."
                        )
                    }
                }
                .disabled(current == name)
            }
            Divider()
            Button("New Section…", systemImage: "folder.badge.plus") {
                session.newBotSection = MacBotSectionTarget(bot: bot, route: route)
            }
        } label: {
            Label("Move To Section", systemImage: "folder")
        }
    }
}

/// A conversation's Archive and Restore actions in the thread column.
struct MacThreadMenuActions: View {
    @EnvironmentObject private var session: MacSession
    let bot: Bot
    let threadId: String
    let title: String
    let archived: Bool

    var body: some View {
        let route = session.archiveRoute
        if session.canArchiveThread(bot: bot, threadId: threadId) {
            archiveButton(on: route)
        }
    }

    @ViewBuilder private func archiveButton(on route: UUID) -> some View {
        if archived {
            Button("Restore", systemImage: "archivebox.fill") {
                Task {
                    await session.archiveThread(
                        bot: bot,
                        threadId: threadId,
                        archived: false,
                        notice: "Restored \(title).",
                        on: route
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
                        notice: "Archived \(title).",
                        on: route
                    )
                }
            }
            .help("Hide this conversation from the list")
        }
    }
}

private struct MacRoomEdit: Identifiable {
    enum Field { case name, section, members }
    let id = UUID()
    let room: Room
    let field: Field
    let route: UUID
}

private struct MacRoomMenuActions: View {
    @EnvironmentObject private var session: MacSession
    let room: Room
    @Binding var edit: MacRoomEdit?

    var body: some View {
        let current = BotOrganize.normalizedSection(room.section)
        let route = session.archiveRoute
        if session.hasNativeRooms || (session.harnessClient != nil && HostedRoomChange.isAvailable(in: room)) {
            Button("Rename Room…", systemImage: "pencil") {
                edit = MacRoomEdit(room: room, field: .name, route: route)
            }
            .disabled(!session.canRenameRoom(room))
        }
        if session.hasNativeRooms && !room.isBotToBot {
            Button("Edit Members…", systemImage: "person.2") {
                edit = MacRoomEdit(room: room, field: .members, route: route)
            }
            .disabled(!session.canEditRoomMembers(room))
        }
        Menu {
            Button("No Section") {
                Task { await session.moveRoom(room, section: nil, on: route) }
            }
            .disabled(current == nil)
            ForEach(session.sidebarSectionNames, id: \.self) { name in
                Button(name) {
                    Task { await session.moveRoom(room, section: name, on: route) }
                }
                .disabled(current == name)
            }
            if session.hasNativeRooms {
                Divider()
                Button("New Section…", systemImage: "folder.badge.plus") {
                    edit = MacRoomEdit(room: room, field: .section, route: route)
                }
            }
        } label: {
            Label("Move To Section", systemImage: "folder")
        }
    }
}

private struct HostedRoomResponderMenu: View {
    @EnvironmentObject private var session: MacSession
    let room: Room
    let compact: Bool

    var body: some View {
        let route = session.archiveRoute
        let leads = session.hostedRoomLeads(room)
        let current = title(for: room.defaultResponder, leads: leads)
        Menu {
            option("Everyone Responds", choice: GroupResponder(kind: "everyone"), route: route)
            option("Only When Mentioned", choice: GroupResponder(kind: "mentions"), route: route)
            if !leads.isEmpty {
                Section("Lead Bot") {
                    ForEach(leads) { bot in
                        option(bot.name, choice: GroupResponder(kind: "member", botId: bot.id), route: route)
                    }
                }
            }
        } label: {
            if compact {
                Image(systemName: "person.wave.2")
            } else {
                Label(current, systemImage: "person.wave.2").lineLimit(1)
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .disabled(!session.canEditHostedRoom(room))
        .accessibilityLabel("Default Responder")
        .accessibilityValue(current)
        .help(room.isWorking ? "Wait for the Room to finish before changing the responder." : "Default Responder — \(current)")
    }

    private func title(for responder: GroupResponder, leads: [Bot]) -> String {
        switch responder.kind {
        case "mentions": return "Only When Mentioned"
        case "everyone": return "Everyone Responds"
        default:
            if let id = responder.botId, let lead = leads.first(where: { $0.id.utf8.elementsEqual(id.utf8) }) {
                return "Lead — \(lead.name)"
            }
            return "Choose a Responder"
        }
    }

    private func option(_ title: String, choice: GroupResponder, route: UUID) -> some View {
        let selected = room.defaultResponder == choice
        return Button {
            Task { await session.changeHostedResponder(choice, in: room, on: route) }
        } label: {
            if selected { Label(title, systemImage: "checkmark") }
            else { Text(title) }
        }
        .disabled(selected)
    }
}

private struct MacRoomEditSheet: View {
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    let edit: MacRoomEdit
    @State private var text: String
    @State private var saving = false
    @State private var failure: String?
    @FocusState private var focused: Bool

    init(edit: MacRoomEdit) {
        self.edit = edit
        _text = State(initialValue: edit.field == .name ? edit.room.name : "")
    }

    private var value: String {
        if edit.field == .name && !session.hasNativeRooms { return HostedRoomChange.trimmedName(text) }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var limit: Int { edit.field == .name ? 100 : BotOrganize.sectionMaxLength }
    private var canSave: Bool {
        guard !saving, session.archiveRoute == edit.route,
              edit.field == .name ? session.canRenameRoom(edit.room) : session.hasNativeRooms,
              !value.isEmpty, !value.utf8.contains(0), value.utf16.count <= limit else { return false }
        switch edit.field {
        case .name: return value != edit.room.name
        case .section: return value != BotOrganize.normalizedSection(edit.room.section)
        case .members: return false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(edit.field == .name ? "Rename Room" : "Move to New Section")
                .font(.headline)
            Text(edit.room.name).foregroundStyle(.secondary).lineLimit(2)
            TextField(edit.field == .name ? "Room Name" : "Section Name", text: $text)
                .focused($focused)
                .disabled(saving)
            if value.utf16.count > limit {
                Text("Use a shorter name.").foregroundStyle(.red)
            } else if let failure {
                Text(failure).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saving)
                Button(edit.field == .name ? "Rename" : "Move") {
                    let change: NativeRoomOrganizationChange = edit.field == .name ? .rename(value) : .section(value)
                    saving = true
                    failure = nil
                    Task {
                        defer { saving = false }
                        do {
                            try await session.organizeRoom(edit.room, change: change, on: edit.route)
                            dismiss()
                        } catch {
                            failure = error.localizedDescription
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(24)
        .frame(width: 380)
        .interactiveDismissDisabled(saving)
        .onAppear { focused = true }
        .onChange(of: session.archiveRoute) { _, route in
            if route != edit.route { dismiss() }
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
                        session.withCurrentSidebar { await $0.moveSidebarSection(group.title, up: true) }
                    }
                    Button("Move Down", systemImage: "arrow.down") {
                        session.withCurrentSidebar { await $0.moveSidebarSection(group.title, up: false) }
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
    let queueSummary: NativeMacQueueSidebarSummary?
    @EnvironmentObject private var session: MacSession

    var body: some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                MacBotAvatar(bot: bot, expression: mascotExpression, size: 28, animated: true)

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
                if let queueSummary,
                   queueSummary.waiting + queueSummary.active + queueSummary.attention > 0 {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 6) { queueBadges(queueSummary) }
                        VStack(alignment: .leading, spacing: 1) { queueBadges(queueSummary) }
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func queueBadges(_ summary: NativeMacQueueSidebarSummary) -> some View {
        if summary.attention > 0 {
            queueBadge("\(summary.attention) to Review", color: .red,
                       help: "Queued messages needing review on This Mac, \(summary.attention)")
        }
        if summary.waiting > 0 {
            queueBadge("\(summary.waiting) Waiting", color: .secondary,
                       help: "Messages waiting to send on This Mac, \(summary.waiting)")
        }
        if summary.active > 0 {
            queueBadge("\(summary.active) Active", color: .orange,
                       help: "Queued turns claimed or running on This Mac, \(summary.active)")
        }
    }

    private func queueBadge(_ title: String, color: Color, help: String) -> some View {
        Text(title)
            .font(.caption2)
            .foregroundColor(color)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .help(help)
            .accessibilityLabel(help)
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
    @State private var jobOutputTarget: MacJobOutputTarget?
    @State private var memberEdit: MacRoomEdit?

    var body: some View {
        let jobConversation = session.hostedJobConversation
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
                        MacBotMenuActions(bot: bot, route: session.archiveRoute)
                    }
                    .controlSize(.small)
                    .disabled(!session.canManageBots)
                    .help("Open settings or delete \(bot.name)")
                    .accessibilityLabel("Bot Actions for \(bot.name)")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
                } else if let room = session.activeRoom, session.hasNativeRooms,
                          !room.isBotToBot, room.supportsScopedMessagePins == true {
                    let route = session.archiveRoute
                    Button("Edit Members…", systemImage: "person.2") {
                        memberEdit = MacRoomEdit(room: room, field: .members, route: route)
                    }
                    .controlSize(.small)
                    .disabled(!session.canEditRoomMembers(room))
                    .help("Edit the members, default responder and shared bulletin for this Room.")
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

                    if let jobConversation, !session.hostedBackgroundJobs(for: jobConversation).isEmpty {
                        MacHostedJobSection(
                            conversation: jobConversation, visit: session.composerNavigationRevision,
                            output: $jobOutputTarget
                        )
                        .id(session.composerNavigationRevision)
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
        .task(id: jobConversation) {
            if let jobConversation { await session.loadHostedJobs(for: jobConversation) }
        }
        .onChange(of: jobConversation) { _, _ in jobOutputTarget = nil }
        .sheet(item: $memberEdit) { edit in
            MacRoomMembersSheet(room: edit.room, route: edit.route)
        }
        .sheet(item: Binding<MacJobOutputTarget?>(
            get: {
                guard let jobOutputTarget, session.isCurrentJobOutput(jobOutputTarget) else { return nil }
                return jobOutputTarget
            },
            set: { jobOutputTarget = $0 }
        )) { target in
            MacJobOutputSheet(target: target)
        }
    }
}

private struct MacHostedJobSection: View {
    @EnvironmentObject private var session: MacSession
    let conversation: MacComposerTarget
    let visit: UUID
    @Binding var output: MacJobOutputTarget?
    @State private var confirmation: MacJobStopSelection?
    @State private var submitting = false
    @State private var feedback: String?

    private func selection(_ jobs: [JobSnapshot]) -> MacJobStopSelection? {
        .init(conversation: conversation, visit: visit, jobs: jobs)
    }

    var body: some View {
        let jobs = session.hostedBackgroundJobs(for: conversation)
        let active = jobs.filter { $0.isActive && $0.status != .stopping }
        Section("Background Jobs") {
            ForEach(Array(jobs.enumerated()), id: \.offset) { _, job in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: job.label.isEmpty ? job.id : job.label)
                        .font(.subheadline)
                        .lineLimit(2)
                    Text(verbatim: [job.exitChip, job.host].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let reason = job.queuedReason ?? job.placedReason, !reason.isEmpty {
                        Text(verbatim: reason).font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        if let target = MacJobOutputTarget(conversation: conversation, job: job) {
                            Button("View Output") { output = target }
                        }
                        if let single = selection([job]) {
                            Button("Stop…", role: .destructive) { confirmation = single }
                                .accessibilityLabel("Stop \(job.label.isEmpty ? job.id : job.label)")
                                .disabled(submitting)
                        }
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
                .padding(.vertical, 3)
            }
            if active.count > 1, let all = selection(active) {
                Button("Stop All (\(active.count))…", role: .destructive) { confirmation = all }
                    .buttonStyle(.borderless)
                    .disabled(submitting)
            }
            if submitting {
                ProgressView("Requesting Stop…").controlSize(.small)
            } else if let feedback {
                Text(verbatim: feedback).font(.caption).foregroundStyle(.secondary)
            }
        }
        .alert(
            confirmation?.jobs.count == 1 ? "Stop This Job?" : "Stop These Jobs?",
            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            presenting: confirmation
        ) { request in
            Button(request.jobs.count == 1 ? "Stop Job" : "Stop All", role: .destructive) {
                submit(request)
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            let names = request.jobs.prefix(4).map { $0.label.isEmpty ? $0.id : $0.label }
            let more = request.jobs.count > names.count ? "\nAnd \(request.jobs.count - names.count) more" : ""
            Text(verbatim: names.joined(separator: "\n") + more + "\n\nUnsaved work may be lost.")
        }
    }

    private func submit(_ request: MacJobStopSelection) {
        guard !submitting, session.isCurrentJobVisit(request) else { return }
        submitting = true
        feedback = nil
        Task {
            defer { submitting = false }
            let report: MacJobStopReport
            do {
                report = try await session.requestJobStops(request)
            } catch {
                guard session.isCurrentJobVisit(request) else { return }
                feedback = error.localizedDescription
                return
            }
            guard session.isCurrentJobVisit(request) else { return }
            feedback = report.feedback(total: request.jobs.count)
        }
    }
}

private struct MacJobOutputSheet: View {
    let target: MacJobOutputTarget
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var requestID = UUID()
    @State private var phase: Phase = .loading

    private enum Phase {
        case loading
        case loaded(JobOutput?)
        case failed(String)
    }

    var body: some View {
        let request = requestID
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Job Output")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") {
                    phase = .loading
                    requestID = UUID()
                }
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            if !target.label.isEmpty {
                Text(verbatim: target.label)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
            switch phase {
            case .loading:
                ProgressView("Loading Output")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .loaded(let output):
                if output?.isTruncated == true {
                    Text("Earlier output was omitted.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ScrollView {
                    if let text = output?.text, !text.isEmpty {
                        Text(verbatim: text)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        Text("No output is available.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            case .failed(let reason):
                Text(verbatim: reason)
                    .foregroundStyle(.red)
                    .frame(maxHeight: .infinity, alignment: .topLeading)
                    .accessibilityLabel("Could Not Load Job Output.\u{00A0} \(reason)")
            }
        }
        .padding(20)
        .frame(minWidth: 480, idealWidth: 620, minHeight: 240, idealHeight: 400)
        .task(id: request) { await load(request) }
    }

    private func load(_ request: UUID) async {
        do {
            let output = try await session.readJobOutput(target)
            guard !Task.isCancelled, requestID == request, session.isCurrentJobOutput(target) else { return }
            phase = .loaded(output)
        } catch {
            guard !Task.isCancelled, requestID == request, session.isCurrentJobOutput(target) else { return }
            phase = .failed(error.localizedDescription)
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
/// window can take back a message or stop the conversation's running turn.
struct MacQueuedSendsView: View {
    @EnvironmentObject private var session: MacSession
    @State private var stopConfirmation: MacQueuedThreadStopTarget?

    var body: some View {
        if let conversation = session.composerTarget {
            if conversation.address.host == .nativeThisMac {
                MacNativeQueuedSendsView(conversation: conversation)
            } else {
                let sends = session.queuedSends(for: conversation)
                if !sends.isEmpty {
                    queue(conversation, sends: sends)
                }
            }
        }
    }

    private func queue(_ conversation: MacSession.ComposerTarget, sends: [QueuedSend]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let target = session.queuedThreadStopTarget(for: conversation) {
                Button("Stop Turn for Queue…") { stopConfirmation = target }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .help("Stop the turn in this conversation and let the host process its queue")
                    .padding(.horizontal, 16)
            }
            ForEach(sends, id: \.queueId) { entry in
                MacQueuedSendRow(entry: entry, conversation: conversation)
            }
        }
        .confirmationDialog(
            "Stop the Current Turn?",
            isPresented: Binding(
                get: { stopConfirmation != nil },
                set: { if !$0 { stopConfirmation = nil } }
            ),
            titleVisibility: .visible,
            presenting: stopConfirmation
        ) { target in
            Button("Stop Turn", role: .destructive) {
                Task { await session.stopTurnForQueuedMessages(target) }
            }
            Button("Keep Running", role: .cancel) {}
        } message: { target in
            switch target.conversation.destination {
            case .bot:
                Text("Stopping this turn can also cancel the bot’s routine work and close approvals.\u{00A0} The host decides which waiting message runs next.")
            case .room:
                Text("Stopping this turn cancels waiting responder rounds in the room and closes approvals.\u{00A0} The host decides which waiting message runs next.")
            }
        }
        .onChange(of: session.composerTarget) { _, _ in stopConfirmation = nil }
    }
}

private struct MacNativeQueuedSendsView: View {
    @EnvironmentObject private var session: MacSession
    @State private var edit: Edit?
    @State private var editText = ""
    @State private var editError: String?
    @State private var saveTask: Task<Void, Never>?
    @FocusState private var editFocused: Bool
    let conversation: MacSession.ComposerTarget

    private struct Edit {
        let id = UUID()
        let entry: NativeMacQueuedSend
        let conversation: MacSession.ComposerTarget

        func matches(_ row: NativeMacQueuedSend, in target: MacSession.ComposerTarget) -> Bool {
            conversation == target && entry.submissionID == row.submissionID && entry.id.utf8.elementsEqual(row.id.utf8)
        }
    }

    var body: some View {
        let sends = session.nativeQueuedSends(for: conversation)
        VStack(alignment: .leading, spacing: 4) {
            if sends.count > 3 {
                ScrollView {
                    rows(sends)
                }
                .frame(height: 144)
            } else if !sends.isEmpty {
                rows(sends)
            }
            if session.nativeQueueUnavailable(for: conversation) {
                HStack {
                    Text("Couldn’t load queued messages.")
                    Button("Reload Queue") { Task { await session.reloadNativeQueue(for: conversation) } }
                }
                .font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
            }
            if let edit, edit.conversation == conversation, saveTask == nil,
               !sends.contains(where: { edit.matches($0, in: conversation) }) {
                HStack {
                    Text(verbatim: unavailableEditMessage)
                    Button("Close", action: closeEditor)
                        .keyboardShortcut(.cancelAction)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
            }
            if let message = session.nativeQueueErrorMessage(for: conversation) {
                Text(verbatim: message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
            }
        }
        .onChange(of: conversation) { _, _ in closeEditor() }
        .onDisappear(perform: closeEditor)
    }

    private func rows(_ entries: [NativeMacQueuedSend]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(entries, id: \.submissionID) { entry in
                row(entry)
            }
        }
        .padding(.horizontal, 16)
    }

    private func row(_ entry: NativeMacQueuedSend) -> some View {
        let activeEdit = edit.flatMap { $0.matches(entry, in: conversation) ? $0 : nil }
        return HStack(alignment: .top, spacing: 8) {
            Image(systemName: "clock")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if activeEdit == nil && !entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(verbatim: entry.text).lineLimit(1)
                }
                HStack {
                    Text(status(entry))
                        .help(entry.state == .waiting ? "After restarting BotFleet, queued messages resume when you open This Mac." : "")
                    if entry.attachmentCount > 0 {
                        Text(entry.attachmentCount == 1 ? "1 Attachment" : "\(entry.attachmentCount) Attachments")
                    }
                }
                .foregroundStyle(.secondary)
                if entry.state == .interrupted {
                    Text("This message may already have run.\u{00A0} It won’t run again automatically.\u{00A0} Review the conversation before dismissing it.")
                        .foregroundStyle(.secondary)
                } else if entry.state == .blocked, let failure = entry.failureMessage {
                    Text(verbatim: failure)
                        .foregroundStyle(.secondary)
                }
                if let activeEdit {
                    editor(activeEdit)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if activeEdit != nil {
                EmptyView()
            } else if let action = session.nativeQueueActionInFlight(entry, for: conversation) {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(progressTitle(action))
                }
                .foregroundStyle(.secondary)
            } else {
                if edit == nil, session.isNativeQueueEditCurrent(entry, for: conversation) {
                    Button("Edit") {
                        editText = entry.text
                        editError = nil
                        edit = Edit(entry: entry, conversation: conversation)
                    }
                    .accessibilityLabel("Edit Queued Message")
                }
                if MacSession.NativeQueueAction.cancel.permits(entry) {
                    Button("Cancel") {
                        Task { await session.performNativeQueueAction(.cancel, entry: entry, for: conversation) }
                    }
                    .accessibilityLabel("Cancel Queued Message")
                }
                if MacSession.NativeQueueAction.retry.permits(entry) {
                    Button("Retry") {
                        Task { await session.performNativeQueueAction(.retry, entry: entry, for: conversation) }
                    }
                    .accessibilityLabel("Retry Queued Message")
                }
                if MacSession.NativeQueueAction.dismiss.permits(entry) {
                    Button("Dismiss") {
                        Task { await session.performNativeQueueAction(.dismiss, entry: entry, for: conversation) }
                    }
                    .accessibilityLabel("Dismiss Interrupted Message Notice")
                }
            }
        }
        .font(.caption)
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private var unavailableEditMessage: String {
        if session.nativeQueueUnavailable(for: conversation) { return "Reload the queue before saving this edit." }
        return "This queued message changed before your edit could be saved."
    }

    private func editor(_ edit: Edit) -> some View {
        let current = session.isNativeQueueEditCurrent(edit.entry, for: edit.conversation)
        let replacement = editText.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 4) {
            TextField("Queued Message", text: $editText, axis: .vertical)
                .lineLimit(2...4)
                .focused($editFocused)
                .onAppear { editFocused = true }
                .disabled(saveTask != nil || !current)
            if saveTask == nil, let message = current ? editError : unavailableEditMessage {
                Text(verbatim: message)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Cancel", action: closeEditor)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("Cancel Editing Queued Message")
                    .disabled(saveTask != nil)
                Button("Save") { saveEdit(edit, replacement: replacement) }
                    .keyboardShortcut(.return, modifiers: [.command])
                    .accessibilityLabel("Save Queued Message Edit")
                    .disabled(saveTask != nil || !current || replacement.utf8.elementsEqual(edit.entry.text.utf8)
                        || (replacement.isEmpty && edit.entry.attachmentCount == 0))
                if saveTask != nil {
                    ProgressView().controlSize(.small).accessibilityLabel("Saving Queued Message")
                }
            }
        }
    }

    private func closeEditor() {
        saveTask?.cancel()
        saveTask = nil
        edit = nil
        editText = ""
        editError = nil
        editFocused = false
    }

    private func saveEdit(_ expected: Edit, replacement: String) {
        guard edit?.id == expected.id, saveTask == nil else { return }
        editError = nil
        saveTask = Task {
            do {
                let saved = try await session.editNativeQueueEntry(expected.entry, text: replacement, for: expected.conversation)
                guard !Task.isCancelled, edit?.id == expected.id else { return }
                saveTask = nil
                if saved { closeEditor() } else { editError = unavailableEditMessage }
            } catch {
                guard !Task.isCancelled, edit?.id == expected.id else { return }
                saveTask = nil
                editError = error.localizedDescription
            }
        }
    }

    private func status(_ entry: NativeMacQueuedSend) -> String {
        switch entry.state {
        case .waiting: return "Waiting"
        case .claimed: return "Starting"
        case .blocked: return "Blocked"
        case .committed: return "Sent"
        case .interrupted: return "Review Needed"
        case .settled: return "Finished"
        case .cancelled: return "Cancelled"
        }
    }

    private func progressTitle(_ action: MacSession.NativeQueueAction) -> String {
        switch action {
        case .cancel: return "Cancelling…"
        case .retry: return "Retrying…"
        case .dismiss: return "Dismissing…"
        case .edit: return "Saving…"
        }
    }
}

/// One queued line with the actions the host can apply to this exact row.
struct MacQueuedSendRow: View {
    @EnvironmentObject private var session: MacSession
    @State private var review: MacQueuedSendReview?
    let entry: QueuedSend
    let conversation: MacSession.ComposerTarget

    private var availableReview: MacQueuedSendReview? {
        guard session.canActOnQueuedSends,
              let candidate = MacQueuedSendReview(conversation: conversation, entry: entry),
              candidate.isCurrent(whileShowing: session.composerTarget, entries: session.queuedSends(for: conversation))
        else { return nil }
        return candidate
    }

    private var currentReview: MacQueuedSendReview? {
        guard let review, session.canActOnQueuedSends,
              review.isCurrent(whileShowing: session.composerTarget, entries: session.queuedSends(for: conversation))
        else { return nil }
        return review
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "clock")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            let label = MacQueuedSendReview.rowLabel(for: entry)
            Text(verbatim: label)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(Text(verbatim: "Waiting in this conversation: \(label)"))

            if availableReview != nil {
                Button("Review") {
                    review = availableReview
                }
                .buttonStyle(.plain)
                .font(.caption)
                .help("Read the full queued message and its attachment names")
                .accessibilityLabel("Review Queued Message")
                .popover(isPresented: Binding(
                    get: { currentReview != nil },
                    set: { if !$0 { review = nil } }
                )) {
                    if let review = currentReview {
                        queuedMessageReview(review)
                    }
                }
            }
            if let target = session.queuedSendTarget(for: entry, conversation: conversation) {
                ForEach(MacQueuedSendAction.allCases, id: \.rawValue) { action in
                    Button(action.title) {
                        Task { await session.performQueuedSendAction(action, target: target) }
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .help(action.help)
                    .accessibilityLabel(action.accessibilityLabel)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .onChange(of: currentReview != nil) { _, isCurrent in
            if !isCurrent { review = nil }
        }
    }

    private func queuedMessageReview(_ review: MacQueuedSendReview) -> some View {
        let names = review.attachmentDisplayNames
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Queued Message")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { self.review = nil }
                    .keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !review.text.isEmpty {
                        Text(verbatim: review.text)
                            .textSelection(.enabled)
                    }
                    if !names.isEmpty {
                        Text("Attachments")
                            .font(.subheadline)
                            .accessibilityAddTraits(.isHeader)
                        ForEach(names.indices, id: \.self) { index in
                            Text(verbatim: names[index])
                                .textSelection(.enabled)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 320)
        }
        .padding(16)
        .frame(width: 440)
    }
}

// MARK: - Detail Chat View

struct MacDetailChatView: View {
    @EnvironmentObject private var session: MacSession
    @State private var findTarget: MacSession.ComposerTarget?
    @State private var versionsSheet: MacConversationVersionsSheet.Request?
    @State private var findRequest: UUID?
    @State private var documentTarget: MacSession.DocumentFeedbackTarget?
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

    private var canShowConversationComposer: Bool {
        session.viewedThread == nil || session.isViewingNativeThread
            || session.viewedThreadSendRoute == .perContext
            || session.viewedThreadSendRoute == .switchThenSend
    }

    private var visibleDocumentTarget: MacSession.DocumentFeedbackTarget? {
        guard let documentTarget, session.isDocumentFeedbackCurrent(documentTarget) else { return nil }
        return documentTarget
    }

    var body: some View {
        VStack(spacing: 0) {
            if let target = session.composerTarget {
                let fleetMatch = session.visibleFleetSearchMatch
                let showingMatch = fleetMatch != nil || visibleFindTarget != nil
                let inputText = Binding(
                    get: { session.composerDraft(for: target).text },
                    set: { session.setComposerText($0, for: target) }
                )
                conversationHeader
                Divider()
                factsLine
                Divider()
                HSplitView {
                    ZStack {
                        MacConversationTranscriptView(target: target, inputText: inputText) { target in
                            guard session.isDocumentFeedbackCurrent(target),
                                  documentTarget?.refersToSameDocument(as: target) != true else { return }
                            documentTarget = target
                        }
                        .opacity(showingMatch ? 0 : 1)
                        .allowsHitTesting(!showingMatch)
                        .accessibilityHidden(showingMatch)
                        if let fleetMatch {
                            fleetMatchContent(fleetMatch)
                                .id(fleetMatch.id)
                        } else if let target = visibleFindTarget {
                            MacConversationFindView(target: target, focusRequest: findRequest, inputFocus: $inputFocus) {
                                closeFind(restoreFocus: true)
                            }
                        }
                    }
                    if let target = visibleDocumentTarget {
                        MacDocumentFeedbackPane(target: target) { documentTarget = nil }
                            .id(target.id)
                            .frame(minWidth: 250, idealWidth: 350)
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
                    if let bot = session.activeBot, session.activeRoom == nil {
                        MacContextMeterStrip(
                            bot: bot,
                            threadId: task.threadId,
                            compactReason: "Switch to this conversation before compacting it."
                        )
                    }
                    MacQueuedSendsView()
                    if canShowConversationComposer {
                        MacComposerBar(target: target, inputText: inputText, inputFocus: $inputFocus, onFind: requestFind)
                            .id(target)
                    }
                } else {
                    if let bot = session.activeBot, session.activeRoom == nil {
                        MacContextMeterStrip(bot: bot, threadId: bot.threadId)
                    }

                    MacQueuedSendsView()
                    MacComposerBar(target: target, inputText: inputText, inputFocus: $inputFocus, onFind: requestFind)
                        .id(target)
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
        .sheet(item: $versionsSheet) { request in
            MacConversationVersionsSheet(request: request)
        }
        .onChange(of: session.nativeVersionsTarget) { _, target in
            if target != versionsSheet?.target { versionsSheet = nil }
        }
        .onChange(of: session.composerTarget) { _, _ in
            documentTarget = nil
            closeFind(restoreFocus: false)
            if session.visibleFleetSearchMatch == nil { session.closeFleetSearchMatch() }
        }
        .onChange(of: session.visibleFleetSearchMatch?.id) { _, matchID in
            if matchID == nil {
                session.closeFleetSearchMatch()
            } else {
                closeFind(restoreFocus: false)
            }
        }
        .onChange(of: visibleDocumentTarget) { _, target in
            if target == nil { documentTarget = nil }
        }
        .onChange(of: session.status.isConnected) { _, connected in
            if !connected {
                documentTarget = nil
                closeFind(restoreFocus: false)
                session.closeFleetSearchMatch()
            }
        }
    }

    private func fleetMatchContent(_ match: MacSession.FleetSearchMatch) -> some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                Button("Back to Conversation", action: session.closeFleetSearchMatch)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(10)
            Divider()
            MacConversationMatchContext(messages: match.messages, matchId: match.hit.messageId, senderName: match.hit.name)
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func requestFind() {
        guard session.canFindConversation, let target = session.composerTarget else { return }
        session.closeFleetSearchMatch()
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
            headerIdentity
            Spacer(minLength: 8)
            headerCluster
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// The header's left side: the conversation's identity, the way the
    /// phone's header shows it \— the avatar with its live state and
    /// provider mark, the title with the Bypass badge beside it, and the
    /// subtitle under it.  The title truncates last: everything to its
    /// right yields first.
    @ViewBuilder
    private var headerIdentity: some View {
        HStack(spacing: 10) {
            headerAvatar
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(conversationTitle)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)
                        .layoutPriority(1)
                        .accessibilityAddTraits(.isHeader)
                    if session.activeBot?.bypassPermissions == true {
                        MacBypassBadge()
                    }
                }
                if let subtitle = headerSubtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private var headerSubtitle: String? {
        if let bot = session.activeBot {
            let title = bot.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty { return title }
            return conversationTitle != bot.name ? bot.name : nil
        }
        if let room = session.activeRoom {
            return "\(room.memberIds.count) \(room.memberIds.count == 1 ? "bot" : "bots")"
        }
        return nil
    }

    @ViewBuilder
    private var headerAvatar: some View {
        if let bot = session.activeBot {
            let pill = MacSidebarStatusPill.forBot(
                bot,
                in: session.state,
                isConnected: session.status.isConnected
            )
            let expression = MacMascotExpression.resolve(
                for: bot,
                hasPendingCard: pill.kind == .waiting,
                hasReasoning: (session.state.reasoning[bot.threadId]?.isEmpty == false),
                isConnected: session.status.isConnected
            )
            ZStack(alignment: .bottomTrailing) {
                // One-file TV-Face when crop is tvface; SF Symbol otherwise.
                MacBotAvatar(bot: bot, expression: expression, size: 36, animated: true)
                Circle()
                    .fill(headerStatusDotColor(pill.kind))
                    .frame(width: 9, height: 9)
                    .overlay(Circle().stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5))
            }
            .overlay(alignment: .bottomLeading) {
                if let driverKind = headerProviderDriverKind {
                    MacProviderMarkBadge(
                        driverKind: driverKind,
                        model: BotConversationModelSelection.selection(for: bot, inThread: session.activeThreadId ?? "")?.model
                    )
                    .offset(x: -4, y: 4)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(bot.name), \(expression.displayLabel)")
        } else if session.activeRoom != nil {
            Image(systemName: "person.2.fill")
                .font(.headline)
                .foregroundStyle(.secondary)
                .frame(width: 36, height: 36)
                .background(Color.secondary.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
        }
    }

    private func headerStatusDotColor(_ kind: MacSidebarStatusPill.Kind) -> Color {
        switch kind {
        case .waiting: return .red
        case .working: return .orange
        case .thinking: return .purple
        case .idle: return .green
        case .off, .offline: return .gray
        }
    }

    /// The provider driving the active selection, for the avatar's mark.
    private var headerProviderDriverKind: String? {
        guard let bot = session.activeBot,
              let selection = BotConversationModelSelection.selection(for: bot, inThread: session.activeThreadId ?? "")
        else { return nil }
        return session.instanceDriverKinds[selection.instanceId]
    }

    /// The header's right side.  "Right" is the detail pane's right edge,
    /// not the transcript column's: the header is chrome, and a cluster
    /// floating at the column's edge reads as detached.  As the pane
    /// narrows the cluster yields in a fixed order \— Started first,
    /// then the status word (a small activity spinner stays) \— and
    /// the model control and Find never drop.
    private var headerCluster: some View {
        ViewThatFits(in: .horizontal) {
            headerClusterRow(showsStarted: true, statusAsWord: true)
            headerClusterRow(showsStarted: false, statusAsWord: true)
            headerClusterRow(showsStarted: false, statusAsWord: false)
        }
    }

    private func headerClusterRow(showsStarted: Bool, statusAsWord: Bool) -> some View {
        HStack(spacing: 10) {
            if let status = threadFacts.statusText {
                if statusAsWord {
                    Text(status)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.primary)
                        .lineLimit(1)
                } else {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(status)
                }
            }
            if let bot = session.activeBot {
                headerModelMenu(for: bot)
            } else if let room = session.activeRoom, session.harnessClient != nil,
                      HostedRoomChange.isAvailable(in: room) {
                HostedRoomResponderMenu(room: room, compact: !statusAsWord)
            }
            if showsStarted, let started = threadFacts.startedText {
                Text("Started \(started)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let target = session.nativeVersionsTarget {
                Button("Conversation Versions", systemImage: "arrow.triangle.branch") {
                    versionsSheet = .init(target: target)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Browse versions saved when this conversation was imported")
            }
            Button("Find In Conversation", systemImage: "magnifyingglass", action: requestFind)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .disabled(!session.canFindConversation)
                .help("Find In Conversation (⌘F)")
        }
    }

    private var factsLine: some View {
        MacThreadFactsLine(facts: threadFacts)
    }

    /// Why the model cannot change right now, when it cannot.  The control
    /// stays visible and carries the reason rather than vanishing.
    private var modelChangeBlock: String? {
        guard let bot = session.activeBot else { return nil }
        if !session.canManageBots { return "This session can't manage bots" }
        if session.isViewingOtherThread { return "Switch to this conversation to change its model" }
        if bot.busy == true { return "The model can't change while \(bot.name) is working" }
        return nil
    }

    /// The model menu at the right of the header.  It shows the ACTIVE
    /// selection \— what the thread is actually running, which is
    /// what the facts show \— and choosing writes the thread's own
    /// selection when it carries one, the bot's saved selection otherwise,
    /// through the same save path and validation as the bot editor.
    /// Switching engines stays in the editor.
    @ViewBuilder
    private func headerModelMenu(for bot: Bot) -> some View {
        let threadId = session.activeThreadId ?? ""
        let task = bot.tasks?.first { $0.threadId == threadId }
        let effective = BotConversationModelSelection.selection(for: bot, inThread: threadId)
        let base = task?.modelSelection ?? bot.modelSelection ?? effective
        if let base, let instance = session.modelInstances.first(where: { $0.instanceId == base.instanceId }) {
            Menu {
                if task?.modelSelection != nil {
                    Text("This Conversation Has Its Own Model")
                    Divider()
                } else if let effective, effective != bot.modelSelection {
                    Text("Running \(effective.model) Now")
                    Divider()
                }
                ForEach(ModelLineage.latestOptions(for: instance)) { option in
                    modelChoiceButton(
                        title: option.label,
                        isCurrent: effective?.instanceId == instance.instanceId && effective?.latest == option.classKey
                    ) {
                        let next = MacModelSettings.choosingLatest(option.classKey, in: instance, from: base)
                        Task { await session.changeModelSelection(next, for: bot, inThread: threadId) }
                    }
                }
                ForEach(instance.models.options) { option in
                    modelChoiceButton(
                        title: option.label,
                        isCurrent: effective?.instanceId == instance.instanceId && effective?.latest == nil && effective?.model == option.id
                    ) {
                        let next = MacModelSettings.choosingModel(option.id, in: instance, from: base)
                        Task { await session.changeModelSelection(next, for: bot, inThread: threadId) }
                    }
                }
                let levels = instance.effortLevels(for: base.model)
                if !levels.isEmpty {
                    Divider()
                    Menu("Reasoning") {
                        modelChoiceButton(title: "Engine Default", isCurrent: base.effort == nil) {
                            let next = MacModelSettings.choosingEffort(nil, from: base)
                            Task { await session.changeModelSelection(next, for: bot, inThread: threadId) }
                        }
                        ForEach(levels, id: \.self) { level in
                            modelChoiceButton(title: level, isCurrent: base.effort == level) {
                                let next = MacModelSettings.choosingEffort(level, from: base)
                                Task { await session.changeModelSelection(next, for: bot, inThread: threadId) }
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(threadFacts.modelText ?? "Model")
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .font(.caption)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(modelChangeBlock != nil)
            .help(modelChangeBlock ?? "Change the model \(bot.name) runs on")
            .accessibilityLabel("Model for \(bot.name)")
        } else if let modelText = threadFacts.modelText {
            Text(modelText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func modelChoiceButton(title: String, isCurrent: Bool, choose: @escaping () -> Void) -> some View {
        Button(action: choose) {
            if isCurrent {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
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
        let startedDate = ThreadChatFacts.startedDate(of: task)
        let started = startedDate?.formatted(date: .abbreviated, time: .shortened)
        let startedFull = startedDate.map { date in
            let formatter = DateFormatter()
            formatter.dateFormat = "MMM d, yyyy, h:mm a"
            return formatter.string(from: date)
        }
        let contextText: String? = {
            guard let bot, let task else { return nil }
            let meterSelection = task.modelSelection ?? bot.modelSelection
            let reading = ContextMeterMath.meter(
                used: task.usage?.lastInput,
                reportedWindow: task.usage?.contextWindow,
                catalogWindow: session.catalogWindow(instanceId: meterSelection.instanceId, model: meterSelection.model)
            )
            return reading.percent.map { "\($0)% context" }
        }()
        let isKnownThread = task != nil || session.activeMainThreadId?.utf8.elementsEqual(threadId.utf8) == true
        let address = session.composerTarget?.address
        let matchesDisplayedChat = ThreadChatFacts.matchesConversation(
            address, threadID: threadId, botID: bot?.id, roomID: room?.id
        )
        let sending = ThreadChatFacts.sendAvailability(
            task: task, showsComposer: canShowConversationComposer && !session.isNativeComposerArchived,
            hasRoute: isKnownThread && matchesDisplayedChat,
            connected: session.status.isConnected, isOff: bot?.isOff == true
        )
        return ThreadChatFacts.make(
            status: status,
            model: selection?.model,
            engine: engine,
            task: task,
            startedText: started,
            startedFullText: startedFull,
            contextText: contextText,
            destinationDetails: ThreadChatFacts.destinationDetails(
                hostName: session.shownHost.endpointLabel(thisMacLabel: "This Mac"),
                chatName: bot?.name ?? room?.name,
                threadID: threadId,
                threadTitle: task?.title ?? (bot == nil ? nil : conversationTitle),
                bot: bot,
                room: matchesDisplayedChat && session.status.isConnected ? room : nil,
                roomBots: session.state.bots,
                driverKinds: session.status.isConnected ? session.instanceDriverKinds : [:],
                usesNativeMacEngine: matchesDisplayedChat && address?.host == .nativeThisMac,
                sending: sending
            )
        )
    }
}

/// The conversation's facts line, directly under the header: the
/// always-visible facts in one compact line, each stated once, and a
/// Details button whose popover holds the rest.  This replaces the old
/// expandable strip outright \— the model, the status and the start
/// date moved to the header, and no fact is shown in two places.
private struct MacThreadFactsLine: View {
    @EnvironmentObject private var session: MacSession
    let facts: ThreadChatFacts.Strip
    @State private var showDetails = false

    var body: some View {
        if facts.factsLine != nil || !facts.details.isEmpty || session.conversationStepsTarget != nil {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let line = facts.factsLine {
                    Text(line)
                        .lineLimit(2)
                }
                Spacer(minLength: 8)
                if let target = session.conversationStepsTarget {
                    MacConversationStepsButton(target: target, visit: session.composerNavigationRevision)
                        .id(session.composerNavigationRevision)
                }
                if !facts.details.isEmpty {
                    Button("Details") { showDetails = true }
                        .buttonStyle(.borderless)
                        .help("Conversation Details")
                        .popover(isPresented: $showDetails, arrowEdge: .top) {
                            MacThreadDetailsPopover(facts: facts)
                        }
                }
            }
            .font(.caption)
            .foregroundStyle(Color.secondary)
            .monospacedDigit()
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
    }
}

/// The Details popover: the facts that are not on the facts line, each on
/// its own compact row with the label and the value together.  The
/// caveats live here permanently \— timing coverage, the first-output
/// average with its sample count, and the input split.
private struct MacThreadDetailsPopover: View {
    let facts: ThreadChatFacts.Strip

    var body: some View {
        ViewThatFits(in: .vertical) {
            rows
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                rows
            }
        }
        .font(.caption)
        .padding(12)
        .frame(minWidth: 240, idealWidth: 320, maxWidth: 420, maxHeight: 420, alignment: .leading)
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(facts.details.enumerated()), id: \.offset) { _, row in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(row.label):")
                        .foregroundStyle(.secondary)
                        .layoutPriority(1)
                    Text(row.value)
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// The small mark on a bot that has Bypass Permissions on, beside its
/// name in the header \— the Mac copy of the phone's `BypassBadge`
/// (`App/BypassBadge.swift`), which the Mac target does not compile.
private struct MacBypassBadge: View {
    var body: some View {
        Text("Bypass")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(Color.orange)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Color.orange.opacity(0.16)))
            .accessibilityHidden(true)
    }
}

/// The provider's mark at the header avatar's corner, mirroring the
/// phone's `ProviderMarkView` mapping (`App/ProviderMarkView.swift`) at
/// badge size, over the same artwork \— the imagesets ship in the Mac
/// target's asset catalog too.
private struct MacProviderMarkBadge: View {
    let driverKind: String
    let model: String?

    var body: some View {
        let kind = ProviderMarkRouting.resolvedDriverKind(for: driverKind, model: model)
        Group {
            switch kind {
            case "claude", "claudeAgent":
                Image("ProviderMarkClaude").resizable().scaledToFit().padding(2)
            case "grok", "grokAgent":
                templateMark("ProviderMarkGrok")
            case "grok-bot":
                templateMark("ProviderMarkGrokBot")
            case "deepseek", "deepseekAgent", "dsh", "dshAgent":
                Image("ProviderMarkDeepSeek").resizable().scaledToFit().padding(2)
            case "codex":
                templateMark("ProviderMarkCodex")
            case "openai-compat", "openai":
                templateMark("ProviderMarkOpenAI")
            case "gemini", "geminiAgent", "antigravity", "antigravityAgent":
                Image("ProviderMarkGemini").resizable().scaledToFit().padding(2)
            case "cursor", "cursorAgent":
                templateMark("ProviderMarkCursor")
            case "minimax", "minimaxAgent", "mcode", "mcodeAgent":
                Image("ProviderMarkMiniMax").resizable().scaledToFit().padding(2)
            case "muse", "museAgent":
                Image("ProviderMarkMuseCode").resizable().scaledToFit().padding(2)
            case "boxAgent":
                Image(systemName: "shippingbox")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color.secondary)
            default:
                Text(monogram(kind))
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color.secondary)
            }
        }
        .frame(width: 16, height: 16)
        .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.75))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ProviderMarkRouting.displayName(for: driverKind, model: model))
    }

    private func templateMark(_ name: String) -> some View {
        Image(name)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .padding(2.5)
            .foregroundStyle(Color.primary)
    }

    /// Mirrors the phone's fallback: the driver kind without its Agent
    /// suffix, first letter.
    private func monogram(_ kind: String) -> String {
        var stripped = kind
        if stripped.lowercased().hasSuffix("agent") {
            stripped = String(stripped.dropLast(5))
        }
        return stripped.first.map { String($0).uppercased() } ?? "?"
    }
}

struct MacMessageBubbleView: View {
    @EnvironmentObject private var attachmentSession: MacSession
    let message: Message
    let target: MacSession.ComposerTarget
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
    let onPreviewImage: (Int, String) -> Void
    var readableDocuments: [MacSession.DocumentFeedbackTarget] = []
    var onReadDocument: ((MacSession.DocumentFeedbackTarget) -> Void)?
    /// What this message offers, when the window is talking to a harness
    /// that accepts writes.  Nil leaves the bubble with the three text
    /// actions it always had.
    var actionContext: MacConversationActionContext?
    /// Runs one conversation action against the harness.
    var onConversationAction: ((MacConversationAction) -> Void)?
    // Build the exact quote only when a menu or accessibility action asks for it.
    var makeReplyAction: (() -> (() -> Void)?)?

    @State private var editRequest: MacMessageEditRequest?
    @State private var replyMarkdownDocument: ReplyMarkdownDocument?

    private var threadId: String { target.threadId }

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
                        if let onReply = makeReplyAction?() {
                            Button("Reply…", systemImage: "arrowshape.turn.up.left", action: onReply)
                        }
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
                                if ReplyMarkdownDocument.canSave(message) {
                                    Button("Save as Markdown", systemImage: "square.and.arrow.down", action: saveReplyMarkdown)
                                }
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
                        if let pin = attachmentSession.messagePinTarget(for: message, in: target) {
                            Button(pin.title, systemImage: pin.clearsPin ? "pin.slash" : "pin") {
                                Task { await attachmentSession.applyMessagePin(pin) }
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
                    .accessibilityActions {
                        if let onReply = makeReplyAction?() {
                            Button("Reply…", action: onReply)
                        }
                        if ReplyMarkdownDocument.canSave(message) {
                            Button("Save as Markdown", action: saveReplyMarkdown)
                        }
                        if case .bot = target.destination, let pin = attachmentSession.messagePinTarget(for: message, in: target) {
                            Button(pin.title) { Task { await attachmentSession.applyMessagePin(pin) } }
                        }
                    }
                    .replyMarkdownExporter(document: $replyMarkdownDocument)
                    .onChange(of: target) { _, _ in replyMarkdownDocument = nil }
                if let selection = message.dispatchedModel {
                    Text("Dispatched Model · \(selection.model) (\(selection.instanceId))")
                        .font(.caption)
                        .foregroundStyle(Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 13)
                        .accessibilityLabel("Dispatched Model \(selection.model), Engine Instance \(selection.instanceId)")
                }
                if let timing = message.replyTiming {
                    ReplyTimingView(timing: timing)
                        .padding(.horizontal, 13)
                }
                if let reference = MacSavedRecording(message: message, target: target) {
                    MacSavedRecordingRow(reference: reference, edit: MacRecordingEdit(message: message, target: target))
                        .padding(.horizontal, isUser ? 11 : 13)
                }
                if let details = MacRecordingDetails(message: message) {
                    MacRecordingDetailsView(details: details)
                        .padding(.horizontal, 11)
                        .id(message.id)
                        .id(target)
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
                ForEach(Array(attachedImages.enumerated()), id: \.offset) { position, path in
                    MacAttachedImageView(path: path, messageID: message.id, target: target) {
                        onPreviewImage(position, path)
                    }
                }
                ForEach(Array(attachedFiles.enumerated()), id: \.offset) { _, path in
                    if let target = readableDocuments.first(where: { $0.attachment.path.utf8.elementsEqual(path.utf8) }),
                       let onReadDocument {
                        Button {
                            onReadDocument(target)
                        } label: {
                            Label(target.attachment.name, systemImage: "doc.text")
                                .font(.footnote.weight(.medium))
                        }
                        .buttonStyle(.borderless)
                        .help("Read This Document")
                    } else {
                        Label(ChatAttachments.attachmentBasename(path), systemImage: "doc")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    if let file = ConversationAttachment(threadID: threadId, message: message, path: path) {
                        if file.contentType == "application/pdf" {
                            MacPDFPreviewButton(file: file, target: target)
                                .id(file)
                                .id(target)
                        }
                        ConversationAttachmentSaveButton(file: file, isCurrent: {
                            attachmentSession.isCurrentConversationAttachment(file, for: target)
                        }) { progress in
                            try await attachmentSession.downloadAttachment(file, for: target, progress: progress)
                        }
                        .id(file)
                        .id(target)
                        .buttonStyle(.borderless)
                        .font(.footnote.weight(.semibold))
                    }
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

    private func saveReplyMarkdown() {
        guard replyMarkdownDocument == nil else { return }
        replyMarkdownDocument = ReplyMarkdownDocument(message: message)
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
    @AppStorage(ChatTextSize.defaultsKey) private var textSizeRaw = ChatTextSize.defaultValue.rawValue
    @State private var isExpanded: Bool = false

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded) {
            Text(reasoning)
                .font(ChatTextSize.resolve(textSizeRaw).bodyFont().monospaced())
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
    @AppStorage(ComposerReturnKey.defaultsKey) private var returnKeyRaw: String = ComposerReturnKey.defaultValue.rawValue
    @State private var showsCommands = false
    @State private var lastPromptEdit: MacLastPrompt?
    let target: MacSession.ComposerTarget
    @Binding var inputText: String
    let inputFocus: FocusState<MacConversationInput?>.Binding
    let onFind: () -> Void

    /// A local lookup can outlast this focus or the start of marked text.
    private func canRecallPrompt(in editor: NSTextView) -> Bool {
        inputFocus.wrappedValue == .composer && !showsCommands && inputText.isEmpty
            && lastPromptEdit == nil && NSApp.keyWindow?.firstResponder === editor
            && !editor.hasMarkedText() && editor.string.isEmpty
    }

    private var canSend: Bool {
        guard !showsCommands, session.composerTarget == target else { return false }
        if let newConversationCommand { return newConversationCommand.canSubmit && session.canSubmitMessage }
        if let skillReviewCommand {
            return skillReviewCommand == .review && session.canReviewConversationSkills
        }
        return session.canSubmitMessage && !emptySideQuestion && (
            !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !session.composerDraft(for: target).attachments.isEmpty
        )
    }

    private var newConversationCommand: MacNewConversationCommand? {
        guard MacNewConversationCommand.matches(inputText, for: target),
              let submission = session.composerSubmission(for: target) else { return nil }
        return session.newConversationCommand(for: submission)
    }

    private var skillReviewCommand: MacConversationSkillReview.Command? {
        MacConversationSkillReview.command(in: inputText)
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
        if newConversationCommand != nil { return "New Conversation" }
        if skillReviewCommand != nil { return "Review Conversation for Skills" }
        if sideQuestion != nil { return "Ask Side Question" }
        if target.address.host == .nativeThisMac {
            return session.shouldQueueNativeComposer(for: target) ? "Queue Message" : "Send Message"
        }
        if session.hasActiveTurnOnScreen, session.viewedThread == nil, session.activeRoom == nil {
            return session.busySendMode == .steer ? "Steer Turn" : "Queue Message"
        }
        return "Send Message"
    }

    /// What Return does in this composer, from the setting.  It is read on
    /// every key press, so changing it in Settings takes effect at once.
    private var returnKey: ComposerReturnKey {
        ComposerReturnKey(rawValue: returnKeyRaw) ?? ComposerReturnKey.defaultValue
    }

    private var sendHelp: String {
        if let newConversationCommand { return newConversationCommand.hint }
        if skillReviewCommand == .review { return "Open the skill review for this conversation" }
        if skillReviewCommand == .hasArguments { return "Use /refine on its own" }
        if !session.status.isConnected { return "Reconnect to send messages" }
        if session.isNativeComposerArchived { return "Restore this conversation before sending" }
        if !session.canSubmitMessage { return "Wait for the current send or turn to finish" }
        if emptySideQuestion { return "Add a question after /btw" }
        if sideQuestion != nil {
            return returnKey == .sendsMessage ? "Ask Side Question (Return)" : "Ask Side Question (⌘Return)"
        }
        if session.shouldQueueNativeComposer(for: target) {
            let key = returnKey == .sendsMessage ? "Return" : "⌘Return"
            return "Queue message for the next turn (\(key))"
        }
        if target.address.host == .nativeThisMac {
            return returnKey == .sendsMessage ? "Send message (Return)" : "Send message (⌘Return)"
        }
        if session.hasActiveTurnOnScreen, session.viewedThread == nil, session.activeRoom == nil {
            let key = returnKey == .sendsMessage ? "Return" : "⌘Return"
            return session.busySendMode == .steer
                ? "Steer current turn (\(key); right-click to Queue)"
                : "Queue message for next turn (\(key); right-click to Steer Now)"
        }
        return returnKey == .sendsMessage ? "Send message (Return)" : "Send message (⌘Return)"
    }

    private func submitComposer(busyDelivery: BusySendMode? = nil) {
        guard !showsCommands, session.composerTarget == target else { return }
        if let skillReviewCommand {
            if skillReviewCommand == .review { session.presentSkillReview(for: target) }
            return
        }
        guard let submission = session.composerSubmission(for: target) else { return }
        if let newConversationCommand {
            guard newConversationCommand.canSubmit, session.canSubmitMessage, busyDelivery == nil else { return }
            let revision = session.composerNavigationRevision
            Task { await session.startNewConversation(submission, navigationRevision: revision) }
            return
        }
        if let question = sideQuestion {
            Task {
                if await session.askSideQuestion(question, to: target) {
                    session.finishSideQuestion(submission)
                }
            }
            return
        }
        let delivery = session.shouldQueueNativeComposer(for: target) ? .queue : busyDelivery
        Task {
            await session.sendMessage(submission, busyDelivery: delivery)
        }
    }

    @ViewBuilder
    private var backupMenu: some View {
        if canSend, let submission = session.composerSubmission(for: target) {
            let choices = session.availableNativeBackupChoices(for: submission)
            if let primary = choices.first?.primaryModel {
                let navigationRevision = session.composerNavigationRevision
                Menu("Send With Backup") {
                    Section("Primary Model · \(primary)") {
                        Text("A backup can run only if the primary is held or limited before any output.")
                        ForEach(choices, id: \.self) { backup in
                            Button("Send With \(backup.model)") {
                                Task {
                                    await session.sendMessageWithBackup(
                                        submission, backup: backup, navigationRevision: navigationRevision
                                    )
                                }
                            }
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Send this message with a backup model")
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

            if let newConversationCommand {
                HStack {
                    VStack(alignment: .leading) {
                        if let error = session.newConversationError, error != newConversationCommand.hint {
                            Text(error)
                        }
                        Text(newConversationCommand.hint).foregroundStyle(.secondary)
                    }
                    if newConversationCommand != .checking, newConversationCommand != .busy,
                       newConversationCommand == .unavailable || newConversationCommand == .readFailed ||
                           newConversationCommand == .empty || session.newConversationError != nil,
                       let check = session.newConversationCheck {
                        Button("Check Again") {
                            Task { await session.checkNewConversation(check, retry: true) }
                        }
                        .buttonStyle(.link)
                    }
                }
                .font(.caption)
                .padding(.horizontal, 12)
            }

            if emptySideQuestion {
                Text("Add a question after /btw to ask beside the conversation.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 12)
            }

            if skillReviewCommand == .hasArguments {
                Text("Use /refine on its own to open the skill review.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
            } else if skillReviewCommand == .review, !session.canReviewConversationSkills {
                Text("Skill review is unavailable in this conversation.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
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

            if let error = session.nativeBackupSendError ?? session.composerDraft(for: target).attachmentError {
                Text(error)
                    .font(.caption)
                    .foregroundColor(.red)
                    .padding(.horizontal, 12)
            }

            MacPendingAttachmentStrip(target: target)

            HStack(alignment: .bottom, spacing: 9) {
                MacComposerCommandDiscovery(showsCommands: $showsCommands, draft: inputText, onFind: onFind)
                MacAttachButton(target: target)

                composerInput

                let voiceState = session.voiceState
                let dictationAction = Self.microphoneActionLabel(for: voiceState)
                Button(action: {
                    session.toggleComposerDictation(for: target)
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

                if session.hasActiveTurnOnScreen, let stopTarget = session.composerStopTarget {
                    Button(action: {
                        Task { await session.stopActiveTurn(in: stopTarget) }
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

                backupMenu

                Button(action: { submitComposer() }) {
                    Image(systemName: newConversationCommand == nil
                        ? (session.shouldQueueNativeComposer(for: target) ? "clock.circle.fill" : "arrow.up.circle.fill")
                        : "square.and.pencil")
                        .resizable()
                        .frame(width: 28, height: 28)
                        .foregroundStyle(canSend ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: [.command])
                .contextMenu {
                    if canSend, newConversationCommand == nil, skillReviewCommand == nil,
                       session.canActOnQueuedSends, session.activeRoom == nil {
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
        .task(id: session.newConversationCheck) {
            await session.checkNewConversation(session.newConversationCheck)
        }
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
                        .onKeyPress(.upArrow, phases: .down) { press in
                            guard press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty,
                                  let editor = NSApp.keyWindow?.firstResponder as? NSTextView,
                                  canRecallPrompt(in: editor),
                                  let prompt = session.lastPrompt(for: target) else { return .ignored }
                            if prompt.edit == nil {
                                Task { @MainActor [weak editor] in
                                    await session.recallLastPrompt(prompt) {
                                        guard let editor else { return false }
                                        return canRecallPrompt(in: editor)
                                    }
                                }
                            } else {
                                lastPromptEdit = prompt
                            }
                            return .handled
                        }
                        .focused(inputFocus, equals: .composer)
                        .onKeyPress(phases: .down) { press in
                            guard press.key == .return else { return .ignored }
                            guard press.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
                            switch returnKey.action(
                                shiftHeld: press.modifiers.contains(.shift), canSend: canSend,
                                newConversation: newConversationCommand != nil
                            ) {
                            case .passToEditor: return .ignored
                            case .consume: return .handled
                            case .submit:
                                submitComposer()
                                return .handled
                            }
                        }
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
            .sheet(item: $lastPromptEdit) { prompt in
                MacLastPromptEditor(prompt: prompt)
            }
            .padding(6)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 9))
            .overlay {
                RoundedRectangle(cornerRadius: 9)
                    .strokeBorder(inputFocus.wrappedValue == .composer ? Color.accentColor : Color.secondary.opacity(0.25))
                    .allowsHitTesting(false)
            }
            .modifier(MacAttachmentDropTarget(target: target))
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
