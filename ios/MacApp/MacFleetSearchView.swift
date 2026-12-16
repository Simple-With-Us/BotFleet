import CompanionCore
import SwiftUI

struct MacFleetSearchView: View {
    let target: MacSession.FleetSearchTarget

    @EnvironmentObject private var session: MacSession
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isSearchFocused: Bool
    @State private var query = ""
    @State private var selection: Choice?
    @State private var response: SearchResponse?
    @State private var detail: DetailRequest?
    @State private var context: ContextState?
    @State private var missingChat = false

    private enum Choice: Hashable {
        case chat(SidebarSelection)
        case message(SearchHit)
    }

    private struct SearchResponse {
        let term: String
        let hits: [SearchHit]?
    }

    private struct DetailRequest {
        let id = UUID()
        let hit: SearchHit
    }

    private enum ContextState {
        case loaded(MacSession.FleetSearchMatch)
        case unavailable
        case failed
    }

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var chats: [MacSession.FleetSearchChat] {
        session.namedFleetChats(matching: term, target: target)
    }

    private var hits: [SearchHit] {
        guard response?.term == term else { return [] }
        return response?.hits?.filter { session.ownsFleetSearchHit($0, target: target) } ?? []
    }

    private var openChoice: Choice? {
        if let selection {
            switch selection {
            case .chat(let id) where chats.contains(where: { $0.id == id }):
                return selection
            case .message(let hit) where hits.contains(hit):
                return selection
            default:
                break
            }
        }
        return chats.first.map { .chat($0.id) } ?? hits.first.map(Choice.message)
    }

    var body: some View {
        let currentTerm = term
        let request = detail

        VStack(spacing: 0) {
            if session.fleetSearchTarget == target {
                header
                Divider()
                if let request {
                    messageContext(request)
                } else {
                    results
                }
                Divider()
                footer
            }
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 410, idealHeight: 500)
        .onChange(of: session.fleetSearchTarget) { _, current in
            if current != target { dismiss() }
        }
        .onChange(of: currentTerm) { _, _ in
            selection = nil
            missingChat = false
        }
        .task { isSearchFocused = true }
        .task(id: currentTerm) { await search(currentTerm) }
        .task(id: request?.id) {
            if let request { await loadContext(request) }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if let detail {
                Button("Back to Results", systemImage: "chevron.left") { showResults() }
                    .labelStyle(.iconOnly)
                    .help("Back to Search Results")
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: detail.hit.name).font(.headline)
                    if let task = detail.hit.task {
                        Text(verbatim: task).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            } else {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search Fleet", text: $query, prompt: Text("Search Bots, Rooms, and Messages"))
                    .textFieldStyle(.roundedBorder)
                    .focused($isSearchFocused)
            }
        }
        .padding(12)
    }

    private var footer: some View {
        HStack {
            if missingChat {
                Text("This Conversation Is No Longer Available")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .help("Close Fleet Search")
            if detail == nil {
                Button("Open") {
                    if let openChoice { open(openChoice) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(openChoice == nil)
                .help("Open the Selected Search Result")
            } else if case .loaded(let match) = context, session.canOpenFleetSearchMatch(match, target: target) {
                Button("Open Conversation") {
                    if session.openFleetSearchMatch(match, target: target) {
                        dismiss()
                    } else {
                        missingChat = true
                    }
                }
                .keyboardShortcut(.defaultAction)
                .help("Open This Conversation at the Matching Message")
            }
        }
        .padding(12)
    }

    @ViewBuilder
    private var results: some View {
        if term.isEmpty {
            notice("Enter a Name or Message Text")
        } else if chats.isEmpty && hits.isEmpty {
            searchStatus
        } else {
            List(selection: $selection) {
                if !chats.isEmpty {
                    Section("Bots and Rooms") {
                        ForEach(chats) { chat in
                            let isRoom: Bool = if case .room = chat.id { true } else { false }
                            Label(chat.name, systemImage: isRoom ? "person.3" : "bubble.left")
                                .accessibilityHint(isRoom ? "Open Room" : "Open Bot")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                                .tag(Choice.chat(chat.id))
                                .onTapGesture(count: 2) { open(.chat(chat.id)) }
                        }
                    }
                }
                Section("Messages") {
                    if hits.isEmpty {
                        searchStatus
                            .frame(minHeight: 36)
                    } else {
                        ForEach(hits) { hit in
                            messageResult(hit)
                                .tag(Choice.message(hit))
                                .onTapGesture(count: 2) { open(.message(hit)) }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var searchStatus: some View {
        if term.count < 2 {
            notice("Enter at Least Two Characters to Search Messages")
        } else if term.utf8.count > 512 {
            notice("Shorten the Search Text")
        } else if response?.term != term {
            ProgressView("Searching…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if response?.hits == nil {
            notice("Couldn’t Search Messages")
        } else if chats.isEmpty {
            notice("No Matches")
        } else {
            notice("No Matching Messages")
        }
    }

    private func messageResult(_ hit: SearchHit) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: hit.name).fontWeight(.semibold)
                if let task = hit.task {
                    Text(verbatim: task).foregroundStyle(.secondary)
                }
                Spacer()
                if hit.at.isFinite, hit.at > 0 {
                    Text(Date(timeIntervalSince1970: hit.at / 1_000), format: .dateTime.month().day().hour().minute())
                        .foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            if !hit.onActivePath {
                Text("Saved Branch").font(.caption).foregroundStyle(.secondary)
            }
            Text(highlightedSnippet(hit)).lineLimit(3)
        }
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .help("Show This Message in Context")
    }

    private func highlightedSnippet(_ hit: SearchHit) -> AttributedString {
        var snippet = AttributedString(hit.snippet)
        let length = hit.snippet.utf16.count
        guard hit.matchStart >= 0, hit.matchStart < length, hit.matchLength > 0,
              hit.matchLength <= length - hit.matchStart,
              let matched = Range(NSRange(location: hit.matchStart, length: hit.matchLength), in: hit.snippet),
              let start = AttributedString.Index(matched.lowerBound, within: snippet),
              let end = AttributedString.Index(matched.upperBound, within: snippet) else { return snippet }
        snippet[start..<end].inlinePresentationIntent = .stronglyEmphasized
        return snippet
    }

    @ViewBuilder
    private func messageContext(_ request: DetailRequest) -> some View {
        switch context {
        case .loaded(let match) where session.ownsFleetSearchHit(request.hit, target: target):
            MacConversationMatchContext(messages: match.messages, matchId: request.hit.messageId, senderName: request.hit.name)
                .id(request.id)
        case .loaded, .unavailable:
            notice("This Message Is No Longer Available")
        case .failed:
            notice("Couldn’t Load This Message")
        case nil:
            ProgressView("Loading Message…").frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func notice(_ title: LocalizedStringKey) -> some View {
        Text(title).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func open(_ choice: Choice) {
        guard detail == nil, session.fleetSearchTarget == target else { return }
        switch choice {
        case .chat(let id):
            if session.openFleetSearchChat(id, target: target) {
                dismiss()
            } else {
                missingChat = true
            }
        case .message(let hit):
            guard hits.contains(hit) else { return }
            context = nil
            isSearchFocused = false
            missingChat = false
            detail = DetailRequest(hit: hit)
        }
    }

    private func showResults() {
        detail = nil
        context = nil
        missingChat = false
        isSearchFocused = true
    }

    private func search(_ term: String) async {
        guard !Task.isCancelled, term == self.term, session.fleetSearchTarget == target else { return }
        response = nil
        guard term.count >= 2, term.utf8.count <= 512 else { return }
        let hits: [SearchHit]?
        do {
            try await Task.sleep(for: .milliseconds(200))
            hits = try await session.searchFleetMessages(term, target: target)
        } catch {
            hits = nil
        }
        guard !Task.isCancelled, term == self.term, session.fleetSearchTarget == target else { return }
        response = SearchResponse(term: term, hits: hits)
    }

    private func loadContext(_ request: DetailRequest) async {
        let result: ContextState
        do {
            result = .loaded(try await session.fleetSearchContext(request.hit, target: target))
        } catch MacSession.ConversationFindError.missingMessage {
            result = .unavailable
        } catch let error as APIError where error.isNotFound {
            result = .unavailable
        } catch {
            result = .failed
        }
        guard !Task.isCancelled, detail?.id == request.id, session.fleetSearchTarget == target else { return }
        context = result
    }
}

struct MacFleetSearchCommand: View {
    @FocusedValue(\.searchFleet) private var searchFleet

    var body: some View {
        Button("Search Fleet…") { searchFleet?() }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(searchFleet == nil)
            .help("Search Bot and Room Names and Messages Across This Fleet")
    }
}

extension FocusedValues {
    @Entry var searchFleet: (() -> Void)?
}
