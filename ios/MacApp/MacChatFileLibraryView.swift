import CompanionCore
import SwiftUI

struct MacChatFileLibraryView: View {
    let connection: MacChatFileConnection
    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var botID: String?
    @State private var historyTarget: MacComposerTarget?
    @State private var items: [MacChatFileItem.ID: MacChatFileItem] = [:]
    @State private var cursors: [MacComposerTarget: Cursor] = [:]
    @State private var pagesRead = 0
    @State private var indexing = true
    @State private var pending: Request?
    @State private var error: String?

    private static let recentChatLimit = 96
    private static let recentMessageLimit = 25
    private static let itemLimit = 2_400
    private static let pageLimit = 24

    private enum Cursor: Equatable {
        case firstPage
        case before(String)
        case exhausted
    }

    private enum Action {
        case history(MacComposerTarget, Cursor)
        case open(MacChatFileItem)
    }

    private struct Request {
        let id = UUID()
        let action: Action
    }

    private struct Group: Identifiable {
        let id: String
        let name: String
        let rows: [Row]
    }

    private struct Row: Identifiable {
        let item: MacChatFileItem
        let conversation: MacChatFileConversation
        var id: MacChatFileItem.ID { item.id }
    }

    private var isCurrent: Bool { session.chatFileConnection == connection }
    private var conversations: [MacChatFileConversation] { isCurrent ? session.chatFileConversations : [] }
    private var atLimit: Bool { items.count >= Self.itemLimit || pagesRead >= Self.pageLimit }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Chat Files").font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            if isCurrent {
                library
            } else {
                ContentUnavailableView("Connection Changed", systemImage: "externaldrive.badge.xmark")
            }
        }
        .padding(18)
        .frame(minWidth: 620, idealWidth: 720, minHeight: 420, idealHeight: 540)
        .task(id: connection) { await indexRecentMessages() }
        .task(id: pending?.id) {
            if let pending { await run(pending) }
        }
        .onChange(of: isCurrent) { _, current in
            guard !current else { return }
            items.removeAll()
            cursors.removeAll()
            pending = nil
            dismiss()
        }
    }

    private var library: some View {
        let conversations = conversations
        let byTarget = Dictionary(uniqueKeysWithValues: conversations.map { ($0.target, $0) })
        let bots = Dictionary(grouping: conversations, by: \.botID).values.compactMap(\.first)
            .sorted { $0.botName.localizedStandardCompare($1.botName) == .orderedAscending }
        let scoped = conversations.filter { botID == nil || $0.botID == botID }
        let results = items.values.compactMap { item -> Row? in
            guard let conversation = byTarget[item.id.target], botID == nil || conversation.botID == botID,
                  item.matches(query: query, conversation: conversation) else { return nil }
            return Row(item: item, conversation: conversation)
        }.sorted { $0.item.date > $1.item.date }
        let grouped = Dictionary(grouping: results, by: { $0.conversation.botID })
        let sections = bots.compactMap { bot in
            grouped[bot.botID].map { Group(id: bot.botID, name: bot.botName, rows: $0) }
        }
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("Search Files and Chat Text", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Search Files and Chat Text")
                Picker("Bot", selection: $botID) {
                    Text("All Bots").tag(nil as String?)
                    ForEach(bots, id: \.botID) { bot in Text(bot.botName).tag(Optional(bot.botID)) }
                }
                .fixedSize()
                .onChange(of: botID) { _, _ in historyTarget = nil }
            }
            Text("Search covers recent loaded messages and the history you load here.\u{00A0} Files are identified by their stored names.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if indexing {
                ProgressView("Reading Recent Messages…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if results.isEmpty {
                ContentUnavailableView("No Files Found", systemImage: "doc.text.magnifyingglass",
                                       description: Text("Try a different search or load earlier messages."))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(sections) { group in
                    Section(group.name) {
                        ForEach(group.rows) { row in fileRow(row) }
                    }
                }
                .listStyle(.inset)
            }
            Divider()
            historyControls(scoped)
            if let error { Text(verbatim: error).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func fileRow(_ row: Row) -> some View {
        let item = row.item
        return HStack(spacing: 10) {
            Image(systemName: item.isImage ? "photo" : "doc")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: item.filename).lineLimit(1)
                if !item.excerpt.isEmpty {
                    Text(verbatim: item.excerpt).lineLimit(1).foregroundStyle(.secondary)
                }
                HStack {
                    Text(verbatim: row.conversation.title)
                    Text(item.date, format: .dateTime.month().day().hour().minute())
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Open Conversation") { start(.open(item)) }
                .accessibilityLabel("Open Conversation for \(item.filename)")
                .disabled(pending != nil)
        }
    }

    private func historyControls(_ conversations: [MacChatFileConversation]) -> some View {
        HStack {
            Picker("Conversation History", selection: $historyTarget) {
                Text("Choose Conversation").tag(nil as MacComposerTarget?)
                ForEach(conversations) { conversation in
                    Text("\(conversation.botName) · \(conversation.title)").tag(Optional(conversation.target))
                }
            }
            if pending != nil { ProgressView().controlSize(.small) }
            if let historyTarget, conversations.contains(where: { $0.target == historyTarget }) {
                let cursor = cursors[historyTarget] ?? .firstPage
                Button(cursor == .firstPage ? "Load Conversation" : "Load Earlier Messages") {
                    start(.history(historyTarget, cursor))
                }
                .disabled(indexing || pending != nil || atLimit || cursor == .exhausted)
                if cursor == .exhausted {
                    Text("No Earlier Messages").font(.caption).foregroundStyle(.secondary)
                }
            }
            if atLimit {
                Text("This Session’s History Limit Is Reached").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func start(_ action: Action) {
        guard isCurrent, pending == nil else { return }
        error = nil
        pending = Request(action: action)
    }

    private func indexRecentMessages() async {
        guard isCurrent else { return }
        let snapshots = conversations.prefix(Self.recentChatLimit).map { conversation in
            let thread = conversation.target.threadId
            let messages = session.state.transcript(forThread: thread)
            let recent = Array(messages.suffix(Self.recentMessageLimit))
            let hasEarlier = messages.count > recent.count || session.state.hasMore[thread] != false
            return (conversation, recent, hasEarlier)
        }
        let initial = await Self.items(in: snapshots.map { ($0.0, $0.1) }, limit: Self.itemLimit)
        guard !Task.isCancelled, isCurrent else { return }
        add(initial)
        for (conversation, messages, hasEarlier) in snapshots where !messages.isEmpty {
            if let oldest = messages.first?.id, hasEarlier, ConversationImage.isRouteID(oldest) {
                cursors[conversation.target] = .before(oldest)
            } else if !hasEarlier {
                cursors[conversation.target] = .exhausted
            }
        }
        let selected = session.composerTarget
        historyTarget = conversations.first { $0.target == selected }?.target
        indexing = false
    }

    private func run(_ request: Request) async {
        guard !Task.isCancelled, isCurrent, pending?.id == request.id else { return }
        defer { if pending?.id == request.id { pending = nil } }
        do {
            switch request.action {
            case .open(let item):
                try await session.openChatFileConversation(item)
                guard !Task.isCancelled, isCurrent else { return }
                dismiss()
            case .history(let target, let cursor):
                try await loadHistory(target, cursor: cursor, requestID: request.id)
            }
        } catch {
            guard !Task.isCancelled, isCurrent, pending?.id == request.id else { return }
            self.error = if case .open = request.action {
                "The attachment’s original message is unavailable."
            } else {
                "Could not load messages for that conversation."
            }
        }
    }

    private func loadHistory(_ target: MacComposerTarget, cursor: Cursor, requestID: UUID) async throws {
        guard !atLimit, (cursors[target] ?? .firstPage) == cursor,
              let conversation = conversations.first(where: { $0.target == target }) else { return }
        let before: String?
        switch cursor {
        case .firstPage: before = nil
        case .before(let id): before = id
        case .exhausted: return
        }
        let page = try await session.chatFileHistoryPage(for: target, before: before)
        let newItems = await Self.items(in: [(conversation, page.messages)], limit: Self.itemLimit)
        guard !Task.isCancelled, isCurrent, pending?.id == requestID,
              conversations.contains(where: { $0.target == target }) else { return }
        add(newItems)
        pagesRead += 1
        if page.hasMore == true, let oldest = page.messages.first?.id,
           oldest != before, ConversationImage.isRouteID(oldest) {
            cursors[target] = .before(oldest)
        } else {
            cursors[target] = .exhausted
        }
    }

    private func add(_ newItems: [MacChatFileItem]) {
        for item in newItems {
            if items.count >= Self.itemLimit { break }
            items[item.id] = item
        }
    }

    @concurrent private static func items(
        in pages: [(MacChatFileConversation, [Message])], limit: Int
    ) async -> [MacChatFileItem] {
        var matches: [MacChatFileItem] = []
        for (conversation, messages) in pages {
            for message in messages.reversed() {
                let remaining = limit - matches.count
                guard !Task.isCancelled, remaining > 0 else { return matches }
                matches.append(contentsOf: MacChatFileItem.referenced(in: message, conversation: conversation).prefix(remaining))
            }
        }
        return matches
    }
}
